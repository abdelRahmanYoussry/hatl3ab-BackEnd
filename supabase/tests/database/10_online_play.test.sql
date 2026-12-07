-- Online rooms, part B: picking cells, hidden answers, reveal, judging
-- (GameEngine scoring), helpers, waiting for a dropped player, finishing.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner, team1 captain), u2 (team1), u3 (team2 captain), u4 (team2).
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000001' || lpad(n::text, 2, '0'))::uuid,
       'play' || n || '@test.local',
       jsonb_build_object('first_name', 'P' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10091000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 4) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000001' || lpad(n::text, 2, '0'))::uuid
$$;
create function tests.login(n integer) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.u(n), 'role', 'authenticated')::text, true);
end;
$$;
create function tests.room() returns uuid language sql as $$ select (val ->> 'id')::uuid from tests.t where key = 'room' $$;
create function tests.code() returns text language sql as $$ select val ->> 'code' from tests.t where key = 'room' $$;
create function tests.s() returns jsonb language sql as $$ select val from tests.t where key = 'state' $$;
create function tests.see(n integer) returns jsonb language plpgsql as $$
begin
  perform tests.login(n);
  return public.get_room_game(tests.room());
end;
$$;
grant execute on all functions in schema tests to authenticated;

-- Content: 6 categories, paid questions only (2 per tier = one game).
insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000010', 'Play test');
insert into public.categories (id, section_id, name_ar)
select ('ca100000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000010', 'Cat ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'QUESTION-TEXT ' || v.value || ' #' || i, 'SECRET-ANSWER'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000010';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000010' order by name_ar)
$$;
grant execute on function tests.cats() to authenticated;

-- A paid game: no free game, one game in the owner's balance.
update public.app_settings set value = '0' where key = 'free_games_per_account';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin');

select has_table('public', 'room_questions', 'room_questions table exists');
select has_table('public', 'room_answers', 'room_answers table exists');

-- ===========================================================================
-- Set up and start the room
-- ===========================================================================
set local role authenticated;
select tests.login(1);
insert into t values ('room', public.create_room(tests.cats(), 'Online night', 'Lions', 'Eagles',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend'], 'team1'));
select tests.login(2);
select public.join_room(tests.code(), 'team1');
select tests.login(3);
select public.join_room(tests.code(), 'team2');
select tests.login(4);
select public.join_room(tests.code(), 'team2');

select tests.login(2);
select throws_ok($$select public.get_room_game(tests.room())$$, 'P0001', 'room_not_found',
  'there is no game before the start');

select tests.login(1);
select public.start_room(tests.room());

insert into t values ('state', tests.see(2));
select is(jsonb_array_length(tests.s() -> 'cells'), 36, 'the board has 36 cells');
select ok(tests.s()::text !~ 'QUESTION-TEXT' and tests.s()::text !~ 'SECRET-ANSWER',
  'the board carries no question text and no answers');
select ok(tests.s() -> 'active' = 'null'::jsonb, 'no question is open yet');
select is(tests.s() #>> '{game,turn}', 'team1', 'team 1 starts');

-- ===========================================================================
-- Picking: only the captain of the team whose turn it is
-- ===========================================================================
select tests.login(2);
select throws_ok($$select public.pick_cell(tests.room(), 0)$$, 'P0001', 'forbidden',
  'a player who is not the captain cannot pick');
select tests.login(3);
select throws_ok($$select public.pick_cell(tests.room(), 0)$$, 'P0001', 'forbidden',
  'the other team''s captain cannot pick');
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(1))$$, 'P0001', 'forbidden',
  'only the team whose turn it is uses helpers');

-- Ambush on the board, then pick.
select tests.login(1);
select throws_ok($$select public.use_room_helper(tests.room(), 'bounceBack')$$, 'P0001', 'invalid_helper_usage',
  'a team can only use helpers it picked');
select throws_ok($$select public.use_room_helper(tests.room(), 'twoAnswers')$$, 'P0001', 'no_open_question',
  'question helpers need an open question');
select lives_ok($$select public.use_room_helper(tests.room(), 'ambush')$$, 'ambush is armed on the board');
select is(tests.see(1) #>> '{game,pending_ambush}', 'team1', 'the armed ambush shows on the board');
select throws_ok($$select public.use_room_helper(tests.room(), 'ambush')$$, 'P0001', 'invalid_helper_usage',
  'a helper is used once');
select throws_ok($$select public.pick_cell(tests.room(), 99)$$, 'P0001', 'invalid_argument',
  'an unknown slot is rejected');

select lives_ok($$select public.pick_cell(tests.room(), 0)$$, 'the captain picks a cell');
insert into t values ('q1', (select tests.see(1) -> 'active'));
select is((select val ->> 'ambush_by' from t where key = 'q1'), 'team1', 'the armed ambush applies to this question');
select ok(tests.see(1) #> '{game,pending_ambush}' = 'null'::jsonb, 'the ambush is no longer pending');
select ok((select val #>> '{question,question_text}' from t where key = 'q1') ~ 'QUESTION-TEXT',
  'the open question is shown');
select ok((select val -> 'reveal' from t where key = 'q1') = 'null'::jsonb, 'nothing is revealed yet');
select throws_ok($$select public.pick_cell(tests.room(), 1)$$, 'P0001', 'question_open',
  'one question at a time');

reset role;
select is((select count(*) from public.user_question_history where user_id = tests.u(1)), 1::bigint,
  'the opened question counts as played for the owner who paid');
set local role authenticated;

-- ===========================================================================
-- Hidden answers
-- ===========================================================================
select tests.login(1);
select lives_ok($$select public.use_room_helper(tests.room(), 'twoAnswers')$$, 'twoAnswers on the open question');

select tests.login(2);
select throws_ok($$select public.submit_answer(tests.room(), array['a', 'b', 'c'])$$, 'P0001', 'invalid_answers',
  'three answers are too many');
select throws_ok($$select public.submit_answer(tests.room(), array['  '])$$, 'P0001', 'invalid_answers',
  'an empty answer is rejected');
select lives_ok($$select public.submit_answer(tests.room(), array['T1-ANSWER-A', 'T1-ANSWER-B'])$$,
  'any player of a team sends its answer (two with twoAnswers)');
select is(tests.see(2) #> '{active,my_answers}', '["T1-ANSWER-A", "T1-ANSWER-B"]'::jsonb,
  'a team sees its own answer');
select tests.login(1);
select throws_ok($$select public.submit_answer(tests.room(), array['other'])$$, 'P0001', 'answer_already_sent',
  'the first send is final for the team');

insert into t values ('state', tests.see(4)) on conflict (key) do update set val = excluded.val;
select ok(tests.s()::text !~ 'T1-ANSWER', 'the other team cannot see the answer before the reveal');
select is(tests.s() #> '{active,sent}', '{"team1": true, "team2": false}'::jsonb,
  'the other team sees that team 1 sent');
select tests.login(4);
select throws_ok($$select public.submit_answer(tests.room(), array['x', 'y'])$$, 'P0001', 'invalid_answers',
  'twoAnswers only helps the team that used it');

select tests.login(1);
select throws_ok($$select public.judge(tests.room(), 'team1')$$, 'P0001', 'not_revealed',
  'judging waits for the reveal');

-- Team 2 sends: both sent -> revealed.
select tests.login(4);
select lives_ok($$select public.submit_answer(tests.room(), array['T2-ANSWER'])$$, 'team 2 sends');
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{active,reveal,answer_text}', 'SECRET-ANSWER', 'revealed once both teams sent');
select is(tests.s() #> '{active,reveal,team1_answers}', '["T1-ANSWER-A", "T1-ANSWER-B"]'::jsonb,
  'the reveal shows team 1''s answers');
select is(tests.s() #> '{active,reveal,team2_answers}', '["T2-ANSWER"]'::jsonb,
  'the reveal shows team 2''s answer');
select tests.login(3);
select throws_ok($$select public.submit_answer(tests.room(), array['late'])$$, 'P0001', 'answers_closed',
  'no answers after the reveal');

-- ===========================================================================
-- Judging (owner only), ambush scoring
-- ===========================================================================
select tests.login(2);
select throws_ok($$select public.judge(tests.room(), 'team1')$$, 'P0001', 'forbidden',
  'only the room owner judges');
select tests.login(1);
select lives_ok($$select public.judge(tests.room(), 'team1')$$, 'the owner gives the points to team 1');
insert into t values ('state', tests.see(1)) on conflict (key) do update set val = excluded.val;
select is((tests.s() #>> '{game,team1_score}')::int, 200, 'team 1 gets the points');
select is((tests.s() #>> '{game,team2_score}')::int, -200, 'ambush: team 2 loses the same points');
select is(tests.s() #>> '{game,turn}', 'team2', 'the turn passes to team 2');
select is(tests.s() #>> '{cells,0,answered_by}', 'team1', 'the cell is closed with its verdict');
select ok(tests.s() -> 'active' = 'null'::jsonb, 'the board is back');
select throws_ok($$select public.judge(tests.room(), 'team1')$$, 'P0001', 'no_open_question',
  'a closed question cannot be judged again');

-- ===========================================================================
-- bounceBack and benchPlayer (team 2's turn)
-- ===========================================================================
select tests.login(3);
select throws_ok($$select public.pick_cell(tests.room(), 0)$$, 'P0001', 'cell_closed', 'a closed cell cannot be picked');
select lives_ok($$select public.pick_cell(tests.room(), 1)$$, 'team 2''s captain picks');
select lives_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(2))$$, 'team 2 benches a team 1 player');
select throws_ok($$select public.use_room_helper(tests.room(), 'twoAnswers', null)$$, 'P0001', 'invalid_helper_usage',
  'helpers stay the team''s own picks');

insert into t values ('state', tests.see(2)) on conflict (key) do update set val = excluded.val;
select ok(tests.s() #> '{active,question}' = 'null'::jsonb and (tests.s() #>> '{active,is_benched}')::boolean,
  'the benched player does not see the question');
select ok(tests.s()::text !~ 'QUESTION-TEXT', 'the question text is nowhere in the benched player''s state');
select tests.login(2);
select throws_ok($$select public.submit_answer(tests.room(), array['x'])$$, 'P0001', 'answers_closed',
  'the benched player cannot answer');
select ok(tests.see(1) #>> '{active,question,question_text}' ~ 'QUESTION-TEXT',
  'the benched player''s teammates still see the question');

select tests.login(3);
select lives_ok($$select public.use_room_helper(tests.room(), 'bounceBack')$$, 'team 2 bounces the question back');
select is(tests.see(3) #>> '{active,answering_team}', 'team1', 'team 1 answers now');
select tests.login(4);
select throws_ok($$select public.submit_answer(tests.room(), array['x'])$$, 'P0001', 'answers_closed',
  'after bounceBack the asking team cannot answer');

select tests.login(1);
select lives_ok($$select public.submit_answer(tests.room(), array['T1-BOUNCED'])$$, 'team 1 answers the bounced question');
select ok(tests.see(1) #> '{active,revealed_at}' <> 'null'::jsonb, 'revealed once the bounced-to team sent');
select throws_ok($$select public.judge(tests.room(), 'team2')$$, 'P0001', 'invalid_verdict',
  'after bounceBack only the bounced-to team can win');
select lives_ok($$select public.judge(tests.room(), 'nobody')$$, 'the owner rules nobody');
insert into t values ('state', tests.see(1)) on conflict (key) do update set val = excluded.val;
select is((tests.s() #>> '{game,team1_score}')::int, 0, 'bounceBack: a wrong answer costs the bounced-to team');
select is((tests.s() #>> '{game,team2_score}')::int, -200, 'team 2 is unchanged');

-- bounceBack only before the asking team sent.
select tests.login(1);
select lives_ok($$select public.pick_cell(tests.room(), 2)$$, 'team 1 picks');
select lives_ok($$select public.submit_answer(tests.room(), array['T1'])$$, 'team 1 sends');
reset role;
update public.games set team1_helpers = array['ambush','twoAnswers','bounceBack'] where id = (select game_id from public.rooms where id = tests.room());
set local role authenticated;
select tests.login(1);
select throws_ok($$select public.use_room_helper(tests.room(), 'bounceBack')$$, 'P0001', 'answer_already_sent',
  'bounceBack is refused once the asking team sent');

-- ===========================================================================
-- The countdown
-- ===========================================================================
select is(tests.see(1) #> '{active,revealed_at}', 'null'::jsonb, 'still hidden while team 2 thinks');
select lives_ok($$select public.reveal_if_due(tests.room())$$, 'reveal_if_due before the end does nothing');
select is(tests.see(1) #> '{active,revealed_at}', 'null'::jsonb, 'nothing revealed early');
reset role;
update public.room_questions set reveal_due_at = now() - interval '1 second'
where room_id = tests.room() and judged_at is null;
set local role authenticated;
select tests.login(4);
select throws_ok($$select public.submit_answer(tests.room(), array['too late'])$$, 'P0001', 'answers_closed',
  'no answers after the countdown');
select lives_ok($$select public.reveal_if_due(tests.room())$$, 'any member asks for the reveal');
select ok(tests.see(4) #> '{active,revealed_at}' <> 'null'::jsonb, 'revealed when the countdown ran out');
select tests.login(1);
select lives_ok($$select public.judge(tests.room(), 'nobody')$$, 'nobody gets the points');

-- ===========================================================================
-- callFriend pauses the countdown
-- ===========================================================================
select tests.login(3);
select lives_ok($$select public.pick_cell(tests.room(), 3)$$, 'team 2 picks');
select lives_ok($$select public.use_room_helper(tests.room(), 'callFriend')$$, 'team 2 calls a friend');
select is(
  (select extract(epoch from reveal_due_at - opened_at)::int from public.room_questions
   where room_id = tests.room() and judged_at is null),
  null, 'room_questions are not readable by players');
reset role;
select is(
  (select extract(epoch from reveal_due_at - opened_at)::int from public.room_questions
   where room_id = tests.room() and judged_at is null),
  150, 'the countdown gets the call''s 60 seconds');
update public.room_questions set reveal_due_at = now() - interval '1 second'
where room_id = tests.room() and judged_at is null;
set local role authenticated;
select tests.login(1);
select public.reveal_if_due(tests.room());
select lives_ok($$select public.judge(tests.room(), 'nobody')$$, 'question closed');

-- ===========================================================================
-- Waiting for a dropped player
-- ===========================================================================
reset role;
update public.room_members set last_seen_at = now() - interval '60 seconds'
where room_id = tests.room() and user_id = tests.u(4);
set local role authenticated;
select tests.login(1);
select is(tests.see(1) -> 'waiting_for', jsonb_build_array(tests.u(4)), 'the dropped player shows as awaited');
select throws_ok($$select public.pick_cell(tests.room(), 4)$$, 'P0001', 'room_waiting',
  'no new cell while a dropped player may still come back');
reset role;
update public.room_members set last_seen_at = now() - interval '200 seconds'
where room_id = tests.room() and user_id = tests.u(4);
set local role authenticated;
select tests.login(1);
select lives_ok($$select public.pick_cell(tests.room(), 4)$$, 'after the wait the game goes on');

-- ===========================================================================
-- Score buttons and finishing
-- ===========================================================================
select tests.login(3);
select throws_ok($$select public.adjust_room_score(tests.room(), 'team2', 1)$$, 'P0001', 'forbidden',
  'only the owner adjusts scores');
select tests.login(1);
select lives_ok($$select public.adjust_room_score(tests.room(), 'team2', 1)$$, 'the owner adds 100 to team 2');
select is((tests.see(1) #>> '{game,team2_score}')::int, -100, 'scores move by score_step');

select tests.login(2);
select throws_ok($$select public.finish_room(tests.room())$$, 'P0001', 'forbidden', 'only the owner ends the game');
select tests.login(1);
select lives_ok($$select public.finish_room(tests.room())$$, 'the owner ends the game');
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{room,status}', 'finished', 'the room is finished');
select is(tests.s() #>> '{game,status}', 'finished', 'the game is finished');
select is(tests.s() #>> '{game,winner}', 'team1', 'the winner shows for everyone');
select tests.login(1);
select throws_ok($$select public.pick_cell(tests.room(), 5)$$, 'P0001', 'room_not_found',
  'a finished room takes no more moves');

select * from finish();
rollback;

-- Online rooms, playing (0018, 0023, 0024): only the owner acts. Picking cells, back
-- to the board, reveal, judging (GameEngine scoring), helpers, the timer with
-- friend calls and pauses, finishing.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner, team1), u2 (team1), u3, u4 (team2).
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

-- ===========================================================================
-- Set up and start the room: u1, u2 (team 1), u3, u4 (team 2)
-- ===========================================================================
set local role authenticated;
select tests.login(1);
insert into t values ('room', public.create_room(tests.cats(), 'Online night'));
select tests.login(3);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');
select tests.login(2);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team1');
select tests.login(4);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');
select throws_ok($$select public.get_room_game(tests.room())$$, 'P0001', 'room_not_found',
  'there is no game before the start');

select tests.login(1);
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend']);
select public.start_room(tests.room());

insert into t values ('state', tests.see(2));
select is(jsonb_array_length(tests.s() -> 'cells'), 36, 'the board has 36 cells');
select ok(tests.s()::text !~ 'QUESTION-TEXT' and tests.s()::text !~ 'SECRET-ANSWER',
  'the board carries no question text and no answers');
select ok(tests.s() -> 'active' = 'null'::jsonb, 'no question is open yet');
select is(tests.s() #>> '{game,turn}', 'team1', 'team 1 starts');

-- ===========================================================================
-- Only the owner's buttons work
-- ===========================================================================
do $$ begin perform tests.login(2); end $$;
select throws_ok(format('select public.%s', call), 'P0001', 'forbidden', 'a player cannot call ' || call)
from unnest(array[
  'pick_cell(tests.room(), 0)', 'use_room_helper(tests.room(), ''ambush'')', 'return_to_board(tests.room())',
  'reveal_answer(tests.room())', 'end_call_friend(tests.room())', 'judge(tests.room(), ''team1'')',
  'adjust_room_score(tests.room(), ''team2'', 1)', 'finish_room(tests.room())']) call;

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

select lives_ok($$select public.pick_cell(tests.room(), 0)$$, 'the owner opens a cell');
select is(tests.see(4) #>> '{active,ambush_by}', 'team1', 'the armed ambush applies to this question');
select ok(tests.see(4) #> '{game,pending_ambush}' = 'null'::jsonb, 'the ambush is no longer pending');
select ok(tests.see(4) #>> '{active,question,question_text}' ~ 'QUESTION-TEXT', 'everyone sees the open question');
select ok(tests.see(1) -> 'active' -> 'reveal' = 'null'::jsonb and tests.see(1)::text !~ 'SECRET-ANSWER',
  'nobody has the answer yet, not even the owner');
select tests.login(1);
select throws_ok($$select public.pick_cell(tests.room(), 1)$$, 'P0001', 'question_open', 'one question at a time');
select throws_ok($$select public.judge(tests.room(), 'team1')$$, 'P0001', 'not_revealed',
  'judging waits for the reveal');

-- ===========================================================================
-- Back to the board, until the answer is revealed
-- ===========================================================================
select lives_ok($$select public.return_to_board(tests.room())$$, 'the owner goes back to the board');
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select ok(tests.s() -> 'active' = 'null'::jsonb, 'the board is back for everyone');
select is(tests.s() #>> '{cells,0,closed}', 'false', 'the cell stays open');
select is(tests.s() #>> '{game,turn}', 'team1', 'the same team picks again');
select is(tests.s() #> '{game,team1_used_helpers}', '["ambush"]'::jsonb, 'the used helper stays used');
select ok(tests.s() #> '{game,pending_ambush}' = 'null'::jsonb, 'and the ambush is spent');
reset role;
select is((select count(*) from public.user_question_history where user_id = tests.u(1)), 0::bigint,
  'a question left for the board is not played');
-- The ambush again, to score with it below.
update public.games set team1_used_helpers = '{}' where id = (select game_id from public.rooms where id = tests.room());
set local role authenticated;

select tests.login(1);
select throws_ok($$select public.return_to_board(tests.room())$$, 'P0001', 'no_open_question', 'nothing to leave');
select throws_ok($$select public.reveal_answer(tests.room())$$, 'P0001', 'no_open_question', 'nothing to reveal');
select public.use_room_helper(tests.room(), 'ambush');
select lives_ok($$select public.pick_cell(tests.room(), 0)$$, 'the same cell opens again');
select lives_ok($$select public.use_room_helper(tests.room(), 'twoAnswers')$$, 'twoAnswers on the open question');
select is(tests.see(3) #>> '{active,two_answers_team}', 'team1', 'everyone sees that team 1 has two answers');

-- ===========================================================================
-- Reveal, and back to the question
-- ===========================================================================
select tests.login(1);
select throws_ok($$select public.reveal_answer(tests.room(), false)$$, 'P0001', 'not_revealed',
  'back to the question only after the answer');
select lives_ok($$select public.reveal_answer(tests.room())$$, 'the owner reveals the answer');
insert into t values ('state', tests.see(4)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{active,reveal,answer_text}', 'SECRET-ANSWER', 'everyone gets the answer');
select is(tests.s() #>> '{active,answer_shown}', 'true', 'and shows it');
select tests.login(1);
select is(public.reveal_answer(tests.room(), false) #>> '{active,answer_shown}', 'false', 'back to the question');
select throws_ok($$select public.return_to_board(tests.room())$$, 'P0001', 'answers_closed',
  'no way back to the board once the answer was seen');
select throws_ok($$select public.use_room_helper(tests.room(), 'callFriend')$$, 'P0001', 'answers_closed',
  'no helpers once the answer was seen');
reset role;
select is((select count(*) from public.user_question_history where user_id = tests.u(1)), 1::bigint,
  'the revealed question counts as played for the owner who paid');
select is((select count(*) from public.user_question_history where user_id <> tests.u(1)), 0::bigint,
  'and for nobody else');
set local role authenticated;

-- ===========================================================================
-- Judging, ambush scoring
-- ===========================================================================
select tests.login(1);
select lives_ok($$select public.judge(tests.room(), 'team1')$$, 'the owner gives the points to team 1');
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is((tests.s() #>> '{game,team1_score}')::int, 200, 'team 1 gets the points');
select is((tests.s() #>> '{game,team2_score}')::int, -200, 'ambush: team 2 loses the same points');
select is(tests.s() #>> '{game,turn}', 'team2', 'the turn passes to team 2');
select is(tests.s() #>> '{cells,0,answered_by}', 'team1', 'the cell is closed with its verdict');
select ok(tests.s() -> 'active' = 'null'::jsonb, 'the board is back');
select tests.login(1);
select throws_ok($$select public.judge(tests.room(), 'team1')$$, 'P0001', 'no_open_question',
  'a closed question cannot be judged again');

-- ===========================================================================
-- benchPlayer and bounceBack (team 2's turn, still the owner's buttons)
-- ===========================================================================
select throws_ok($$select public.pick_cell(tests.room(), 0)$$, 'P0001', 'cell_closed', 'a closed cell cannot be picked');
select lives_ok($$select public.pick_cell(tests.room(), 1)$$, 'the owner opens a cell for team 2');
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(4))$$, 'P0001', 'invalid_helper_usage',
  'a team 2 player is for team 1 to bench, and it did not pick the helper');
select lives_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(2))$$, 'a team 1 player sits out');
select throws_ok($$select public.use_room_helper(tests.room(), 'twoAnswers')$$, 'P0001', 'invalid_helper_usage',
  'helpers stay the team''s own picks');

insert into t values ('state', tests.see(2)) on conflict (key) do update set val = excluded.val;
select ok(tests.s() #> '{active,question}' = 'null'::jsonb and (tests.s() #>> '{active,is_benched}')::boolean,
  'the benched player does not see the question');
select ok(tests.s()::text !~ 'QUESTION-TEXT', 'the question text is nowhere in the benched player''s state');
select ok(tests.see(3) #>> '{active,question,question_text}' ~ 'QUESTION-TEXT', 'the others still see it');

select tests.login(1);
select is(public.use_room_helper(tests.room(), 'bounceBack') #>> '{active,answering_team}', 'team1',
  'bounceBack: team 1 answers now');
select public.reveal_answer(tests.room());
select throws_ok($$select public.judge(tests.room(), 'team2')$$, 'P0001', 'invalid_verdict',
  'after bounceBack only the bounced-to team can win');
select lives_ok($$select public.judge(tests.room(), 'nobody')$$, 'the owner rules nobody');
insert into t values ('state', tests.see(1)) on conflict (key) do update set val = excluded.val;
select is((tests.s() #>> '{game,team1_score}')::int, 0, 'bounceBack: a wrong answer costs the bounced-to team');
select is((tests.s() #>> '{game,team2_score}')::int, -200, 'team 2 is unchanged');

-- ===========================================================================
-- The timer: counts up, stops for a friend call and while the owner is away.
-- now() is fixed inside a transaction, so the rows move back instead.
-- ===========================================================================
select tests.login(1);
select is(public.pick_cell(tests.room(), 2) #>> '{active,elapsed_seconds}', '0', 'the timer starts at 0');
reset role;
update public.room_questions set opened_at = now() - interval '50 seconds'
where room_id = tests.room() and judged_at is null;
set local role authenticated;
select is(tests.see(3) #>> '{active,elapsed_seconds}', '50', 'it counts up, the same for everyone');

select tests.login(1);
select is(public.use_room_helper(tests.room(), 'callFriend') #>> '{active,call_friend_seconds}', '60',
  'a friend call runs for 60 seconds');
reset role;
update public.room_questions
set opened_at = opened_at - interval '20 seconds', call_friend_from = call_friend_from - interval '20 seconds',
    call_friend_until = call_friend_until - interval '20 seconds'
where room_id = tests.room() and judged_at is null;
set local role authenticated;
select is(tests.see(4) #>> '{active,call_friend_seconds}', '40', '20 seconds into the call');
select is(tests.see(4) #>> '{active,elapsed_seconds}', '50', 'the question timer waits for the call');

-- The owner drops now, in the middle of the call, for 5 minutes.
reset role;
update public.room_questions
set opened_at = opened_at - interval '300 seconds', call_friend_from = call_friend_from - interval '300 seconds',
    call_friend_until = call_friend_until - interval '300 seconds'
where room_id = tests.room() and judged_at is null;
update public.room_members set last_seen_at = now() - interval '300 seconds'
where room_id = tests.room() and user_id = tests.u(1);
set local role authenticated;
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{room,paused}', 'true', 'the owner dropped: paused');
select is(tests.s() #>> '{active,elapsed_seconds}', '50', 'the question timer stands still');
select is(tests.s() #>> '{active,call_friend_seconds}', '40', 'and so does the call');

select tests.login(1);
select public.room_heartbeat(tests.room());
select is(tests.see(3) #>> '{active,elapsed_seconds}', '50', 'still, until the owner continues');
select tests.login(1);
select public.resume_room(tests.room());
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{room,paused}', 'false', 'the owner is back, on the same question');
select is(tests.s() #>> '{active,elapsed_seconds}', '50', 'the timer goes on from where it stood');
select is(tests.s() #>> '{active,call_friend_seconds}', '40', 'the call too');

select tests.login(1);
select ok(public.end_call_friend(tests.room()) #> '{active,call_friend_seconds}' = 'null'::jsonb,
  'the owner ends the call early');
reset role;
update public.room_questions
set opened_at = opened_at - interval '7 seconds', call_friend_from = call_friend_from - interval '7 seconds',
    call_friend_until = call_friend_until - interval '7 seconds'
where room_id = tests.room() and judged_at is null;
set local role authenticated;
select is(tests.see(2) #>> '{active,elapsed_seconds}', '57', 'and the question timer runs again');

-- Away again, with no call running.
reset role;
update public.room_questions
set opened_at = opened_at - interval '100 seconds', call_friend_from = call_friend_from - interval '100 seconds',
    call_friend_until = call_friend_until - interval '100 seconds'
where room_id = tests.room() and judged_at is null;
update public.room_members set last_seen_at = now() - interval '100 seconds'
where room_id = tests.room() and user_id = tests.u(1);
set local role authenticated;
select tests.login(1);
select public.join_room(tests.code());
select public.resume_room(tests.room());
select is(tests.see(2) #>> '{active,elapsed_seconds}', '57', 'a second pause is left out as well');

-- ===========================================================================
-- Another player drops: the owner plays on
-- ===========================================================================
reset role;
update public.room_members set last_seen_at = now() - interval '60 seconds'
where room_id = tests.room() and user_id = tests.u(4);
set local role authenticated;
select tests.login(1);
select public.reveal_answer(tests.room());
select lives_ok($$select public.judge(tests.room(), 'nobody')$$, 'nobody gets the points');
select lives_ok($$select public.pick_cell(tests.room(), 3)$$, 'the game goes on without the dropped player');
select public.reveal_answer(tests.room());
select public.judge(tests.room(), 'nobody');

-- ===========================================================================
-- Score buttons and finishing
-- ===========================================================================
select is(public.adjust_room_score(tests.room(), 'team2', 1) #>> '{game,team2_score}', '-100',
  'the owner moves a score by score_step');

-- The last cell ends the game by itself.
reset role;
update public.game_questions set answered_by = 'nobody'
where game_id = (select game_id from public.rooms where id = tests.room()) and slot < 35 and answered_by is null;
set local role authenticated;
select tests.login(1);
select public.pick_cell(tests.room(), 35);
select public.reveal_answer(tests.room());
select public.judge(tests.room(), 'nobody');
insert into t values ('state', tests.see(3)) on conflict (key) do update set val = excluded.val;
select is(tests.s() #>> '{room,status}', 'finished', 'the room is finished');
select is(tests.s() #>> '{game,status}', 'finished', 'the game is finished');
select is(tests.s() #>> '{game,winner}', 'team1', 'the winner shows for everyone');
select tests.login(1);
select throws_ok($$select public.pick_cell(tests.room(), 5)$$, 'P0001', 'room_not_found',
  'a finished room takes no more moves');

select * from finish();
rollback;

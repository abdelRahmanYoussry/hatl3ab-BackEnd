-- Online fixes from the first device test (0025): why the game is paused, the
-- friend call card before "Start", no benching a team's only player, the
-- heartbeat setting.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner, team1), u2 (team1), u3 (team2). u4 sits with u3 in team 2 for the
-- start (0027) and leaves before the bench test.
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000002' || lpad(n::text, 2, '0'))::uuid,
       'qa' || n || '@test.local',
       jsonb_build_object('first_name', 'Q' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10092000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 4) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000002' || lpad(n::text, 2, '0'))::uuid
$$;
create function tests.login(n integer) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.u(n), 'role', 'authenticated')::text, true);
end;
$$;
create function tests.room() returns uuid language sql as $$ select (val ->> 'id')::uuid from tests.t where key = 'room' $$;
create function tests.code() returns text language sql as $$ select val ->> 'code' from tests.t where key = 'room' $$;
create function tests.see(n integer) returns jsonb language plpgsql as $$
begin
  perform tests.login(n);
  return public.get_room_game(tests.room());
end;
$$;
grant execute on all functions in schema tests to authenticated;

insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000025', 'QA test');
insert into public.categories (id, section_id, name_ar)
select ('ca250000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000025', 'QA ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'Q ' || v.value || ' #' || i, 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000025';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000025' order by name_ar)
$$;
grant execute on function tests.cats() to authenticated;

update public.app_settings set value = '0' where key = 'free_games_per_account';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin');

-- ===========================================================================
-- The heartbeat setting
-- ===========================================================================
select is((select value from public.app_settings where key = 'online_heartbeat_seconds'), '10',
  'the phones send a heartbeat every 10 seconds');

-- ===========================================================================
-- Set up and start
-- ===========================================================================
set local role authenticated;
select tests.login(1);
insert into t values ('room', public.create_room(tests.cats(), 'QA night'));
select tests.login(2);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team1');
select tests.login(3);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');

-- «قسّملي»: never the split already shown.
reset role;
create function tests.split() returns jsonb language sql security definer as $$
  select jsonb_object_agg(user_id, team) from public.room_members where room_id = tests.room()
$$;
grant execute on function tests.split() to authenticated;
set local role authenticated;
select tests.login(1);
insert into t values ('split', tests.split());
select public.shuffle_teams(tests.room());
select isnt(tests.split(), (select val from t where key = 'split'), 'a new split');
update t set val = tests.split() where key = 'split';
select public.shuffle_teams(tests.room());
select isnt(tests.split(), (select val from t where key = 'split'), 'and another one');
update t set val = tests.split() where key = 'split';
select public.shuffle_teams(tests.room());
select isnt(tests.split(), (select val from t where key = 'split'), 'every time');

-- Back to u1, u2 in team 1 and u3 alone in team 2.
select public.set_member_team(tests.room(), tests.u(1), 'team1');
select public.set_member_team(tests.room(), tests.u(2), 'team1');
select public.set_member_team(tests.room(), tests.u(3), 'team2');

select tests.login(4);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');

select tests.login(1);
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['callFriend','benchPlayer','twoAnswers'], array['callFriend','ambush','bounceBack']);
select public.start_room(tests.room());

-- ===========================================================================
-- The friend call card
-- ===========================================================================
select throws_ok($$select public.open_call_friend(tests.room())$$, 'P0001', 'no_open_question',
  'the card needs an open question');
select public.pick_cell(tests.room(), 0);
select is(tests.see(2) #>> '{active,call_friend_waiting}', 'false', 'no card yet');

select tests.login(2);
select throws_ok($$select public.open_call_friend(tests.room())$$, 'P0001', 'forbidden',
  'only the owner opens the card');

select tests.login(1);
select is(public.open_call_friend(tests.room()) #>> '{active,call_friend_waiting}', 'true',
  'the owner opened the card');
select is(tests.see(3) #>> '{active,call_friend_waiting}', 'true', 'the other phones show it');
select ok(tests.see(3) #> '{active,call_friend_seconds}' = 'null'::jsonb, 'the call has not started');
select is(tests.see(3) #>> '{game,team1_used_helpers}', '[]', 'and the helper is not used yet');

select tests.login(1);
select is(public.open_call_friend(tests.room(), false) #>> '{active,call_friend_waiting}', 'false',
  'the owner closed the card');
select public.open_call_friend(tests.room());
select is(public.use_room_helper(tests.room(), 'callFriend') #>> '{active,call_friend_waiting}', 'false',
  '"Start": the card stops waiting');
select is(tests.see(2) #>> '{active,call_friend_seconds}', '60', 'and the call runs');

select tests.login(1);
select throws_ok($$select public.open_call_friend(tests.room())$$, 'P0001', 'invalid_helper_usage',
  'a used friend call cannot be opened again');

-- ===========================================================================
-- benchPlayer: not the only player of a team
-- ===========================================================================
select tests.login(4);
select public.leave_room(tests.room());
select tests.login(1);
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(3))$$, 'P0001',
  'bench_one_player', 'team 2 has one player');
select is(tests.see(1) #>> '{game,team1_used_helpers}', '["callFriend"]', 'the helper stays unused');

-- ===========================================================================
-- Why the game is paused
-- ===========================================================================
select ok(tests.see(2) #> '{room,paused_reason}' = 'null'::jsonb, 'not paused: no reason');
select is(tests.see(2) #>> '{room,heartbeat_seconds}', '10', 'the room tells the phones the heartbeat');

-- The owner drops.
reset role;
update public.room_members set last_seen_at = now() - interval '100 seconds'
where room_id = tests.room() and user_id = tests.u(1);
set local role authenticated;
select tests.login(2);
select public.room_heartbeat(tests.room());
select is(tests.see(2) #>> '{room,paused_reason}', 'away', 'no heartbeat: away');

select tests.login(1);
select public.room_heartbeat(tests.room());
select public.resume_room(tests.room());
select ok(tests.see(2) #> '{room,paused_reason}' = 'null'::jsonb, 'resumed: no reason');
select is((select paused_reason from public.rooms where id = tests.room()), null,
  'the reason is cleared with the pause');

-- The owner presses leave.
select tests.login(1);
select public.leave_room(tests.room());
insert into t values ('state', tests.see(3));
select is((select val #>> '{room,paused}' from t where key = 'state'), 'true', 'left: paused');
select is((select val #>> '{room,paused_reason}' from t where key = 'state'), 'left', 'and the players know why');

select * from finish();
rollback;

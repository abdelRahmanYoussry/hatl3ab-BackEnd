-- Online rooms, part A: create, join, teams, captains, presence, owner
-- hand-over, start, and room games kept off the phones.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- Users u01..u14 (u01 = owner). Every new account has one free game.
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid,
       'room' || n || '@test.local',
       jsonb_build_object('first_name', 'P' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10090000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 14) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000000' || lpad(n::text, 2, '0'))::uuid
$$;
create function tests.login(n integer) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.u(n), 'role', 'authenticated')::text, true);
end;
$$;
create function tests.room() returns uuid language sql as $$ select (val ->> 'id')::uuid from tests.t where key = 'room' $$;
create function tests.code() returns text language sql as $$ select val ->> 'code' from tests.t where key = 'room' $$;
create function tests.member(n integer) returns jsonb language sql as $$
  select m from tests.t, jsonb_array_elements(val -> 'members') m
  where key = 'state' and (m ->> 'user_id')::uuid = tests.u(n)
$$;
grant execute on all functions in schema tests to authenticated;

-- Content: 6 categories with free questions (enough for the free game).
insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000009', 'Rooms test');
insert into public.categories (id, section_id, name_ar)
select ('ca900000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000009', 'Cat ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'free', v.value, 'Q ' || v.value || ' #' || i, 'SECRET-ANSWER'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000009';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000009' order by name_ar)
$$;
grant execute on function tests.cats() to authenticated;

select has_table('public', 'rooms', 'rooms table exists');
select has_table('public', 'room_members', 'room_members table exists');

-- ===========================================================================
-- Create
-- ===========================================================================
set local role anon;
select throws_ok(
  $$select public.create_room(tests.cats(), 'Night', 'A', 'B',
      array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend'], 'team1')$$,
  '42501', null, 'signed-out users cannot create a room');

set local role authenticated;
select tests.login(1);

select throws_ok(
  $$select public.create_room(tests.cats(), 'Night', 'A', 'B',
      array['callFriend','ambush'], array['benchPlayer','bounceBack','callFriend'], 'team1')$$,
  'P0001', 'invalid_helpers', 'the game setup is checked when the room is created');

insert into t values ('room', public.create_room(tests.cats(), 'Online night', 'Lions', 'Eagles',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend'], 'team1'));

select matches(tests.code(), '^HT-[0-9]{4}$', 'the room gets a code like HT-4821');
select is((select val ->> 'status' from t where key = 'room'), 'lobby', 'a new room waits in the lobby');
select is((select (val ->> 'is_owner')::boolean from t where key = 'room'), true, 'the creator owns the room');
select is((select val -> 'members' -> 0 ->> 'is_captain' from t where key = 'room'), 'true',
  'the owner is the first captain of their team');

-- ===========================================================================
-- Join
-- ===========================================================================
select tests.login(2);
select lives_ok(format($$select public.join_room(%L, 'team1')$$, lower(tests.code())),
  'a player joins with the code (any case)');
select tests.login(3);
select lives_ok(format($$select public.join_room(%L, 'team2')$$, substr(tests.code(), 4)),
  'a player joins with just the 4 digits');
select tests.login(4);
select lives_ok(format($$select public.join_room(%L, 'team2')$$, tests.code()), 'a third player joins');

select throws_ok($$select public.join_room('HT-0000', 'team1')$$, 'P0001', 'room_not_found',
  'a wrong code is refused');

select tests.login(2);
insert into t values ('state', public.join_room(tests.code(), 'team2'));
select is(tests.member(2) ->> 'team', 'team1', 'joining again keeps the team');
select is(tests.member(3) ->> 'is_captain', 'true', 'the first player of a team is its captain');
select is(tests.member(4) ->> 'is_captain', 'false', 'later players are not captains');
select is(tests.member(2) ->> 'connected', 'true', 'a player who just called in is connected');

select tests.login(14);
select throws_ok(format($$select public.get_room(%L)$$, tests.room()), 'P0001', 'room_not_found',
  'outsiders cannot read the room');
select is(private.is_room_topic_member('room:' || tests.code()), false, 'outsiders cannot use the realtime channel');
select tests.login(2);
select is(private.is_room_topic_member('room:' || tests.code()), true, 'members can use the realtime channel');

-- ===========================================================================
-- Teams and captains
-- ===========================================================================
select tests.login(4);
select throws_ok(format($$select public.set_member_team(%L, %L, 'team1')$$, tests.room(), tests.u(3)),
  'P0001', 'forbidden', 'a player cannot move someone else');
select throws_ok(format($$select public.set_captain(%L, %L)$$, tests.room(), tests.u(4)),
  'P0001', 'forbidden', 'only the owner picks a captain');

select tests.login(1);
delete from t where key = 'state';
insert into t values ('state', public.set_captain(tests.room(), tests.u(4)));
select is(tests.member(4) ->> 'is_captain', 'true', 'the owner makes a player captain');
select is(tests.member(3) ->> 'is_captain', 'false', 'the old captain of that team steps down');

-- u03 moves to team 1 and back: team 2 keeps u04 as captain.
select tests.login(3);
select lives_ok(format($$select public.set_member_team(%L, %L, 'team1')$$, tests.room(), tests.u(3)),
  'a player moves themselves in the lobby');

-- Fill team 1 (u01, u02, u03 + u05..u07 = 6), then it is full.
select tests.login(5); select public.join_room(tests.code(), 'team1');
select tests.login(6); select public.join_room(tests.code(), 'team1');
select tests.login(7); select public.join_room(tests.code(), 'team1');
select tests.login(8);
select throws_ok(format($$select public.join_room(%L, 'team1')$$, tests.code()), 'P0001', 'team_full',
  'a team holds 6 players at most');

-- Team 2: u04 + u08..u12 = 6, so the room has 12 players.
select tests.login(8);  select public.join_room(tests.code(), 'team2');
select tests.login(9);  select public.join_room(tests.code(), 'team2');
select tests.login(10); select public.join_room(tests.code(), 'team2');
select tests.login(11); select public.join_room(tests.code(), 'team2');
select tests.login(12); select public.join_room(tests.code(), 'team2');
select tests.login(13);
select throws_ok(format($$select public.join_room(%L, 'team2')$$, tests.code()), 'P0001', 'room_full',
  'a room holds 12 players at most');

-- Make room again: u09..u12 leave.
select tests.login(9);  select public.leave_room(tests.room());
select tests.login(10); select public.leave_room(tests.room());
select tests.login(11); select public.leave_room(tests.room());
select tests.login(12); select public.leave_room(tests.room());

-- ===========================================================================
-- Start
-- ===========================================================================
select tests.login(2);
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'forbidden',
  'only the owner starts the game');

select tests.login(1);
delete from t where key = 'state';
insert into t values ('state', public.start_room(tests.room()));
select is((select val ->> 'status' from t where key = 'state'), 'playing', 'the room is playing');
select isnt((select val ->> 'game_id' from t where key = 'state'), null, 'the room has its game');
select is(public.get_balance(), '{"paid_games": 0, "free_games": 0}'::jsonb,
  'the game is charged to the owner (here: the free game)');
select ok((select val::text not like '%SECRET-ANSWER%' from t where key = 'state'),
  'the room state carries no answers');
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'room_not_in_lobby',
  'a room starts once');

select throws_ok(format($$select public.get_game(%L)$$, (select val ->> 'game_id' from t where key = 'state')),
  'P0001', 'room_game', 'the owner cannot download the room game with its answers');
select throws_ok(format($$select public.save_game_progress(%L, 0, 0, 'team1', '{}', '{}', null)$$,
                        (select val ->> 'game_id' from t where key = 'state')),
  'P0001', 'room_game', 'the room game is not saved from a phone');

-- Joining after the start is allowed.
select tests.login(13);
select lives_ok(format($$select public.join_room(%L, 'team2')$$, tests.code()), 'a player joins a running game');
select tests.login(3);
select throws_ok(format($$select public.set_member_team(%L, %L, 'team2')$$, tests.room(), tests.u(3)),
  'P0001', 'forbidden', 'after the start only the owner moves players');

-- ===========================================================================
-- Presence: the owner and a captain away for more than 2 minutes
-- ===========================================================================
reset role;
update public.room_members set last_seen_at = now() - interval '3 minutes' where room_id = tests.room();
update public.room_members set last_seen_at = now()
where room_id = tests.room() and user_id in (tests.u(3), tests.u(8), tests.u(13));
set local role authenticated;

select tests.login(5);
delete from t where key = 'state';
insert into t values ('state', public.room_heartbeat(tests.room()));
select is(tests.member(3) ->> 'is_owner', 'true', 'the owner role goes to the oldest connected player');
select is(tests.member(8) ->> 'is_captain', 'true', 'an away captain hands over to the oldest connected teammate');
select is(tests.member(1) ->> 'connected', 'false', 'the away owner shows as not connected');
select is(tests.member(5) ->> 'connected', 'true', 'a heartbeat marks the player connected');

reset role;
select ok((select count(*) > 0 from realtime.messages where topic = 'room:' || tests.code()),
  'changes are broadcast on the room channel');
set local role authenticated;

-- ===========================================================================
-- Leave: the last one out closes the room and its game
-- ===========================================================================
select tests.login(3);
select public.leave_room(tests.room());
select tests.login(1);
delete from t where key = 'state';
insert into t values ('state', public.get_room(tests.room()));
select isnt((select val ->> 'owner_id' from t where key = 'state'), tests.u(3)::text,
  'when the owner leaves, the role moves on');

select tests.login(1);  select public.leave_room(tests.room());
select tests.login(2);  select public.leave_room(tests.room());
select tests.login(4);  select public.leave_room(tests.room());
select tests.login(5);  select public.leave_room(tests.room());
select tests.login(6);  select public.leave_room(tests.room());
select tests.login(7);  select public.leave_room(tests.room());
select tests.login(8);  select public.leave_room(tests.room());
select tests.login(13); select public.leave_room(tests.room());

reset role;
select is((select status::text from public.rooms where id = tests.room()), 'finished', 'an empty room is closed');
select is((select g.status::text from public.games g join public.rooms r on r.game_id = g.id where r.id = tests.room()),
  'finished', 'and its game is finished');

select * from finish();
rollback;

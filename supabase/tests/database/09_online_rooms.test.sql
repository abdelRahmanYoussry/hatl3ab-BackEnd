-- Online rooms, the lobby (0016, 0023): create, join, setup, removing a player,
-- start, pausing while the owner is away, play again, and room games kept off
-- the phones.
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
select hasnt_table('public', 'room_answers', 'typed answers are gone');
select hasnt_column('public', 'room_members', 'is_captain', 'captains are gone');

-- ===========================================================================
-- Create
-- ===========================================================================
set local role anon;
select throws_ok($$select public.create_room(tests.cats(), 'Night')$$,
  '42501', null, 'signed-out users cannot create a room');

set local role authenticated;
select tests.login(1);
select throws_ok($$select public.create_room(tests.cats(), '  ')$$, 'P0001', 'invalid_game_name',
  'the game name is required');
select throws_ok($$select public.create_room((tests.cats())[1:5], 'Night')$$, 'P0001', 'invalid_categories',
  'a room needs six categories');

reset role;
update public.categories set mode = 'acting' where id = (tests.cats())[6];
set local role authenticated;
select throws_ok($$select public.create_room(tests.cats(), 'Night')$$, 'P0001', 'acting_not_online',
  'acting categories cannot be picked online');
reset role;
update public.categories set mode = 'standard' where id = (tests.cats())[6];
set local role authenticated;

insert into t values ('room', public.create_room(tests.cats(), 'Online night'));
select matches(tests.code(), '^HT-[0-9]{4}$', 'the room gets a code like HT-4821');
select is((select val ->> 'status' from t where key = 'room'), 'lobby', 'a new room waits in the lobby');
select is((select (val ->> 'is_owner')::boolean from t where key = 'room'), true, 'the creator owns the room');
select is((select val ->> 'my_team' from t where key = 'room'), 'team1', 'the owner plays, in team 1');
select is((select val ->> 'team1_name' from t where key = 'room'), null, 'the teams are named later');

-- ===========================================================================
-- Join: into the smaller team
-- ===========================================================================
select tests.login(2);
select is(public.join_room(lower(tests.code())) ->> 'my_team', 'team2', 'a player joins (any case), in the smaller team');
select tests.login(3);
select is(public.join_room(substr(tests.code(), 4)) ->> 'my_team', 'team1', 'a player joins with just the 4 digits');
select tests.login(4);
select is(public.join_room(tests.code()) ->> 'my_team', 'team2', 'the teams fill evenly');
select throws_ok($$select public.join_room('HT-0000')$$, 'P0001', 'room_not_found', 'a wrong code is refused');

select tests.login(14);
select throws_ok(format($$select public.get_room(%L)$$, tests.room()), 'P0001', 'room_not_found',
  'outsiders cannot read the room');
select is(private.is_room_topic_member('room:' || tests.code()), false, 'outsiders cannot use the realtime channel');
select is(public.get_my_rooms(), '[]'::jsonb, 'outsiders have no room to come back to');
select tests.login(2);
select is(private.is_room_topic_member('room:' || tests.code()), true, 'members can use the realtime channel');
select is(public.get_my_rooms() #>> '{0,id}', tests.room()::text, 'a member finds the room to come back to');

-- ===========================================================================
-- The owner sets the lobby up
-- ===========================================================================
select throws_ok(format($$select public.set_member_team(%L, %L, 'team1')$$, tests.room(), tests.u(2)),
  'P0001', 'forbidden', 'a player cannot move, not even themselves');
select throws_ok(format($$select public.update_room(%L, 'A', 'B')$$, tests.room()),
  'P0001', 'forbidden', 'a player cannot name the teams');
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'forbidden',
  'only the owner starts the game');

select tests.login(1);
insert into t values ('state', public.set_member_team(tests.room(), tests.u(2), 'team1'));
select is(tests.member(2) ->> 'team', 'team1', 'the owner moves a player');
select public.set_member_team(tests.room(), tests.u(2), 'team2');
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'invalid_team_name',
  'the teams need names before the start');
select throws_ok(format($$select public.update_room(%L, '  ', 'B')$$, tests.room()), 'P0001', 'invalid_team_name',
  'an empty team name is refused');
select lives_ok(format($$select public.update_room(%L, ' Lions ', 'Eagles')$$, tests.room()), 'the owner names the teams');
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'invalid_helpers',
  'the teams need helpers before the start');
select throws_ok(format($$select public.update_room(%L, p_team1_helpers => array['callFriend'])$$, tests.room()),
  'P0001', 'invalid_helpers', 'three helpers per team');
update t set val = public.update_room(tests.room(),
  p_team1_helpers => array['callFriend','ambush','twoAnswers'],
  p_team2_helpers => array['benchPlayer','bounceBack','callFriend']) where key = 'state';
select is((select val ->> 'team1_name' from t where key = 'state'), 'Lions', 'what is not sent stays as it was');

-- ===========================================================================
-- Room size, and removing a player
-- ===========================================================================
do $$ begin
  for n in 5..12 loop
    perform tests.login(n);
    perform public.join_room(tests.code());
  end loop;
end $$;
select tests.login(13);
select throws_ok(format($$select public.join_room(%L)$$, tests.code()), 'P0001', 'room_full',
  'a room holds 12 players at most');
select tests.login(1);
select throws_ok(format($$select public.set_member_team(%L, %L, 'team1')$$, tests.room(), tests.u(2)),
  'P0001', 'team_full', 'a team holds 6 players at most');

select tests.login(2);
select throws_ok(format($$select public.kick_member(%L, %L)$$, tests.room(), tests.u(3)), 'P0001', 'forbidden',
  'a player cannot remove anyone');
select tests.login(1);
select throws_ok(format($$select public.kick_member(%L, %L)$$, tests.room(), tests.u(1)), 'P0001', 'forbidden',
  'the owner cannot remove themselves');
update t set val = public.kick_member(tests.room(), tests.u(12)) where key = 'state';
select is(tests.member(12), null, 'the owner removes a player');
select tests.login(12);
select throws_ok(format($$select public.join_room(%L)$$, tests.code()), 'P0001', 'room_kicked',
  'a removed player cannot come back with the code');
select throws_ok(format($$select public.get_room(%L)$$, tests.room()), 'P0001', 'room_not_found',
  'a removed player no longer sees the room');

do $$ begin
  for n in 5..11 loop
    perform tests.login(n);
    perform public.leave_room(tests.room());
  end loop;
end $$;
select tests.login(11);
select lives_ok(format($$select public.join_room(%L)$$, tests.code()), 'a player who left may come back');
select public.leave_room(tests.room());

-- ===========================================================================
-- Start
-- ===========================================================================
select tests.login(1);
update t set val = public.start_room(tests.room()) where key = 'state';
select is((select val ->> 'status' from t where key = 'state'), 'playing', 'the room is playing');
select isnt((select val ->> 'game_id' from t where key = 'state'), null, 'the room has its game');
select is(public.get_balance(), '{"paid_games": 0, "free_games": 0}'::jsonb,
  'the game is charged to the owner (here: the free game)');
select ok((select val::text not like '%SECRET-ANSWER%' from t where key = 'state'),
  'the room state carries no answers');
select throws_ok(format($$select public.start_room(%L)$$, tests.room()), 'P0001', 'room_not_in_lobby',
  'a room starts once');
select throws_ok(format($$select public.update_room(%L, 'X', 'Y')$$, tests.room()), 'P0001', 'room_not_in_lobby',
  'the setup is fixed after the start');
select throws_ok(format($$select public.get_game(%L)$$, (select val ->> 'game_id' from t where key = 'state')),
  'P0001', 'room_game', 'the owner cannot download the room game with its answers');
select throws_ok(format($$select public.save_game_progress(%L, 0, 0, 'team1', '{}', '{}', null)$$,
                        (select val ->> 'game_id' from t where key = 'state')),
  'P0001', 'room_game', 'the room game is not saved from a phone');

select tests.login(13);
select lives_ok(format($$select public.join_room(%L)$$, tests.code()), 'a player joins a running game');
select tests.login(1);
select lives_ok(format($$select public.set_member_team(%L, %L, 'team2')$$, tests.room(), tests.u(13)),
  'the owner still places who comes in later');

-- ===========================================================================
-- A player drops: the game goes on
-- ===========================================================================
reset role;
update public.room_members set last_seen_at = now() - interval '10 minutes'
where room_id = tests.room() and user_id = tests.u(4);
set local role authenticated;
select tests.login(3);
update t set val = public.room_heartbeat(tests.room()) where key = 'state';
select is(tests.member(4) ->> 'connected', 'false', 'a player who dropped shows as not connected');
select is((select val ->> 'paused' from t where key = 'state'), 'false', 'the game does not wait for a player');

-- ===========================================================================
-- The owner drops: the game pauses, nobody takes over
-- ===========================================================================
reset role;
update public.room_members set last_seen_at = now() - interval '10 minutes'
where room_id = tests.room() and user_id = tests.u(1);
set local role authenticated;
select tests.login(3);
update t set val = public.room_heartbeat(tests.room()) where key = 'state';
select is((select val ->> 'paused' from t where key = 'state'), 'true', 'the owner dropped: the game is paused');
select is((select (val ->> 'owner_id')::uuid from t where key = 'state'), tests.u(1), 'the owner stays the owner');
reset role;
select is((select count(*) from realtime.messages
           where topic = 'room:' || tests.code() and payload ->> 'event' = 'paused'), 1::bigint,
  'everyone is told once that the game paused');
set local role authenticated;
select public.room_heartbeat(tests.room());
reset role;
select is((select count(*) from realtime.messages
           where topic = 'room:' || tests.code() and payload ->> 'event' = 'paused'), 1::bigint,
  'and not again with every heartbeat');
set local role authenticated;

select tests.login(1);
select is(public.room_heartbeat(tests.room()) ->> 'paused', 'false', 'the owner is back: the game goes on');
reset role;
select is((select count(*) from realtime.messages
           where topic = 'room:' || tests.code() and payload ->> 'event' = 'resumed'), 1::bigint,
  'everyone is told that the game goes on');
set local role authenticated;

-- Leaving on purpose is the same; the code brings the owner back.
select public.leave_room(tests.room());
select tests.login(3);
select is(public.get_room(tests.room()) ->> 'paused', 'true', 'the owner left: paused at once');
select tests.login(1);
select is(public.get_my_rooms() #>> '{0,id}', tests.room()::text, 'the owner finds the game to come back to');
select is(public.join_room(tests.code()) ->> 'paused', 'false', 'the code brings the owner back');

-- A game left for days gives its code back; the owner gets a new one.
reset role;
insert into t values ('old_code', to_jsonb(tests.code()));
update public.rooms set paused_at = now() - interval '8 days' where id = tests.room();
set local role authenticated;
select tests.login(2);
insert into t values ('room2', public.create_room(tests.cats(), 'Another night'));
select is(public.get_room(tests.room()) ->> 'code', null, 'a game paused for a week gives its code back');
select is(public.get_room(tests.room()) ->> 'status', 'playing', 'but it is not lost');
select tests.login(1);
select matches(public.room_heartbeat(tests.room()) ->> 'code', '^HT-[0-9]{4}$', 'the owner is back: a new code');

-- ===========================================================================
-- Finish, then play again
-- ===========================================================================
select throws_ok(format($$select public.replay_room(%L)$$, tests.room()), 'P0001', 'room_not_finished',
  'play again comes after the end');
select public.finish_room(tests.room());
select tests.login(3);
select lives_ok(format($$select public.room_heartbeat(%L)$$, tests.room()), 'players wait in the finished room');
select is(private.is_room_topic_member('room:' || (public.get_room(tests.room()) ->> 'code')), true,
  'and still hear it');
select throws_ok(format($$select public.replay_room(%L)$$, tests.room()), 'P0001', 'forbidden',
  'only the owner plays again');
select tests.login(1);
select throws_ok(format($$select public.replay_room(%L)$$, tests.room()), 'P0001', 'insufficient_balance',
  'play again needs a game in the balance');

reset role;
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin');
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c, 'paid', v, 'P ' || v || ' #' || i, 'SECRET-ANSWER'
from unnest(tests.cats()) c cross join unnest(array[200, 400, 600]) v cross join generate_series(1, 2) i;
-- Someone else took the code meanwhile.
update public.rooms set code = (select code from public.rooms where id = tests.room())
where id = (select (val ->> 'id')::uuid from t where key = 'room2');
insert into t values ('finished_code', (select to_jsonb(code) from public.rooms where id = tests.room()));
set local role authenticated;

select tests.login(1);
update t set val = public.replay_room(tests.room()) where key = 'state';
select is((select val ->> 'status' from t where key = 'state'), 'lobby', 'play again: back to the lobby');
select is((select jsonb_array_length(val -> 'members') from t where key = 'state'), 5, 'with the same players');
select is((select val ->> 'team2_name' from t where key = 'state'), 'Eagles', 'and the same teams');
select isnt((select val -> 'code' from t where key = 'state'), (select val from t where key = 'finished_code'),
  'a code taken meanwhile is replaced');
select is(public.get_balance() ->> 'paid_games', '1', 'nothing is charged before the start');
update t set val = public.start_room(tests.room()) where key = 'state';
select is((select val ->> 'status' from t where key = 'state'), 'playing', 'the new game starts');
select is(public.get_balance() ->> 'paid_games', '0', 'and costs the owner one paid game');

-- ===========================================================================
-- The owner leaves a lobby: the room closes, nothing is charged
-- ===========================================================================
select tests.login(2);
select public.leave_room((select (val ->> 'id')::uuid from t where key = 'room2'));
select is(public.get_room((select (val ->> 'id')::uuid from t where key = 'room2')) ->> 'status', 'finished',
  'a lobby closes when its owner leaves');
select is(public.get_balance() ->> 'free_games', '1', 'without a charge');

select * from finish();
rollback;

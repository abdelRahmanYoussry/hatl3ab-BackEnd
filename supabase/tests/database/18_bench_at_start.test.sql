-- «اقعد على جنب» against a team of one is refused at the start (0027).
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner, team1), u2 (team2), then u3 without a team.
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000004' || lpad(n::text, 2, '0'))::uuid,
       'bench' || n || '@test.local',
       jsonb_build_object('first_name', 'B' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10094000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 3) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000004' || lpad(n::text, 2, '0'))::uuid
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

insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000045', 'Bench test');
insert into public.categories (id, section_id, name_ar)
select ('ca270000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000045', 'Bench ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'Q ' || v.value || ' #' || i, 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000045';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000045' order by name_ar)
$$;
grant execute on function tests.cats() to authenticated;

update public.app_settings set value = '0' where key = 'free_games_per_account';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin');
create function tests.balance() returns integer language sql security definer as $$
  select coalesce(sum(delta), 0)::integer from public.balance_ledger where user_id = tests.u(1)
$$;
grant execute on function tests.balance() to authenticated;

set local role authenticated;
select tests.login(1);
insert into t values ('room', public.create_room(tests.cats(), 'Bench night'));
select public.pick_team(tests.room(), 'team1');
select tests.login(2);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');

-- One player in each team: neither side can take it.
select tests.login(1);
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['callFriend','benchPlayer','twoAnswers'], array['callFriend','ambush','bounceBack']);
select throws_ok($$select public.start_room(tests.room())$$, 'P0001', 'bench_one_player',
  'team 1 took it and team 2 has one player');
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['callFriend','ambush','twoAnswers'], array['callFriend','benchPlayer','bounceBack']);
select throws_ok($$select public.start_room(tests.room())$$, 'P0001', 'bench_one_player',
  'and the other way round');
select is(public.get_room(tests.room()) ->> 'status', 'lobby', 'the room stays in its lobby');
select is(tests.balance(), 1, 'nothing was charged');

-- u3 has no team: the start seats them in team 1, so team 2 may bench now.
select tests.login(3);
select public.join_room(tests.code());
select tests.login(1);
select lives_ok($$select public.start_room(tests.room())$$, 'two players after the seats are given: it starts');
select is(public.get_room(tests.room()) ->> 'status', 'playing', 'playing');
select is(tests.balance(), 0, 'and one game is charged');

select * from finish();
rollback;

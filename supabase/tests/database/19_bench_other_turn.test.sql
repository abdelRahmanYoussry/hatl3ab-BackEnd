-- «اقعد على جنب» goes on the other team's question (0028); the older way of the
-- build 0.1.0+3 still works.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner), u2 in team 1; u3, u4 in team 2.
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000005' || lpad(n::text, 2, '0'))::uuid,
       'turn' || n || '@test.local',
       jsonb_build_object('first_name', 'B' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10095000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 4) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000005' || lpad(n::text, 2, '0'))::uuid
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

insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000055', 'Turn test');
insert into public.categories (id, section_id, name_ar)
select ('ca280000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000055', 'Turn ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'Q ' || v.value || ' #' || i, 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000055';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000055' order by name_ar)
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
insert into t values ('room', public.create_room(tests.cats(), 'Turn night'));
select public.pick_team(tests.room(), 'team1');
select tests.login(2);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team1');
select tests.login(3);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');
select tests.login(4);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');

select tests.login(1);
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['benchPlayer','bounceBack','twoAnswers'], array['callFriend','benchPlayer','bounceBack']);
select public.start_room(tests.room());

-- Team 1's question: team 2 sits u2 out.
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(2))$$, 'P0001', 'no_open_question',
  'only on an open question');
select public.pick_cell(tests.room(), 0);
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer')$$, 'P0001', 'invalid_argument',
  'somebody has to sit out');
insert into t values ('state', public.use_room_helper(tests.room(), 'benchPlayer', tests.u(2)));
select is((select val #>> '{game,team2_used_helpers}' from t where key = 'state'), '["benchPlayer"]',
  'it is team 2''s helper');
select is((select val #>> '{game,team1_used_helpers}' from t where key = 'state'), '[]', 'team 1 keeps its own');
select is((select val #>> '{active,benched_user_id}' from t where key = 'state'), tests.u(2)::text, 'u2 sits out');
select ok(tests.see(2) #> '{active,question}' = 'null'::jsonb, 'and does not see the question');
select ok(tests.see(4) #>> '{active,question,question_text}' is not null, 'the others do');
select tests.login(1);
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(1))$$, 'P0001',
  'invalid_helper_usage', 'once per game');

-- Bounced: the question is team 2's own; team 1 cannot be benched any more.
select public.reveal_answer(tests.room());
select public.judge(tests.room(), 'team1');
select public.pick_cell(tests.room(), 1);
select public.use_room_helper(tests.room(), 'bounceBack');
select throws_ok($$select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(3))$$, 'P0001',
  'invalid_helper_usage', 'not after it bounced');
select public.reveal_answer(tests.room());
select public.judge(tests.room(), 'team1');

-- The older way (0.1.0+3): on team 1's own question, a team 2 player.
select public.pick_cell(tests.room(), 2);
select is(public.use_room_helper(tests.room(), 'benchPlayer', tests.u(3)) #>> '{game,team1_used_helpers}',
  '["benchPlayer"]', 'charged to the team whose turn it is');

select * from finish();
rollback;

-- Online fixes from the second device test (0026): «قسّملي» always splits the
-- players evenly.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
-- One row per shuffle: how it left the teams.
create table tests.splits (players integer, team1 integer, team2 integer, none integer, changed boolean);
set local search_path = tests, public, extensions;

insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000003' || lpad(n::text, 2, '0'))::uuid,
       'split' || n || '@test.local',
       jsonb_build_object('first_name', 'S' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10093000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 7) n;

create function tests.u(n integer) returns uuid language sql as $$
  select ('00000000-0000-4000-8000-0000000003' || lpad(n::text, 2, '0'))::uuid
$$;
create function tests.login(n integer) returns void language plpgsql as $$
begin
  perform set_config('request.jwt.claims',
    jsonb_build_object('sub', tests.u(n), 'role', 'authenticated')::text, true);
end;
$$;

insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000026', 'Split test');
insert into public.categories (id, section_id, name_ar)
select ('ca260000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000026', 'Split ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'Q ' || v.value || ' #' || i, 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000026';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin');

-- The room starts with its owner; each round one more player joins, then the
-- owner shuffles 40 times.
do $$
declare
  v_room   uuid;
  v_code   text;
  v_state  jsonb;
  v_before jsonb;
  v_after  jsonb;
begin
  perform tests.login(1);
  v_state := public.create_room(
    array(select id from public.categories where section_id = '5ec00000-0000-4000-8000-000000000026'), 'Split');
  v_room := (v_state ->> 'id')::uuid;
  v_code := v_state ->> 'code';
  for n in 2..7 loop
    perform tests.login(n);
    perform public.join_room(v_code);
    perform tests.login(1);
    for i in 1..40 loop
      select jsonb_object_agg(user_id, team) into v_before from public.room_members where room_id = v_room;
      perform public.shuffle_teams(v_room);
      select jsonb_object_agg(user_id, team) into v_after from public.room_members where room_id = v_room;
      insert into tests.splits
      select count(*), count(*) filter (where team = 'team1'), count(*) filter (where team = 'team2'),
             count(*) filter (where team is null), v_after is distinct from v_before
      from public.room_members where room_id = v_room;
    end loop;
  end loop;
end;
$$;

select is(count(*)::integer, 40, players || ' players were shuffled 40 times')
from tests.splits group by players order by players;
select is(max(abs(team1 - team2)), players % 2, players || ' players always split evenly')
from tests.splits group by players order by players;
select is(sum(none)::integer, 0, 'nobody is left without a team') from tests.splits;
select ok(bool_and(changed), 'every shuffle changes the teams') from tests.splits;
select ok(count(distinct sign(team1 - team2)) = 2, 'with an odd number either team can get the extra player')
from tests.splits where players = 5;

select * from finish();
rollback;

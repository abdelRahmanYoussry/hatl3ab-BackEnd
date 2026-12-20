-- Room media access (0018): who may read a room question's media in storage.
-- Question media: room members once the cell is opened, except the benched player.
-- Answer media: room members after the reveal. Nobody outside the room.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to authenticated;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to authenticated;
set local search_path = tests, public, extensions;

-- u1 (owner, team1), u2 (team1), u3, u4 (team2),
-- u5 (outsider), u6 (plays an ordinary game on the same questions).
insert into auth.users (id, email, raw_user_meta_data)
select ('00000000-0000-4000-8000-0000000002' || lpad(n::text, 2, '0'))::uuid,
       'media' || n || '@test.local',
       jsonb_build_object('first_name', 'M' || n, 'last_name', 'Test', 'country_code', '+20',
                          'phone', '10092000' || lpad(n::text, 2, '0'), 'birth_date', '1990-01-01',
                          'terms_accepted', true)
from generate_series(1, 6) n;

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
-- The storage paths of the question in a room slot ('q' = question media, 'a' = answer media).
create function tests.path(p_slot integer, p_kind text) returns text language sql as $$
  select val ->> (p_slot::text || p_kind) from tests.t where key = 'paths'
$$;
-- Can user n read the object, through the storage RLS policies?
create function tests.reads(n integer, p_path text) returns boolean language plpgsql as $$
begin
  perform tests.login(n);
  return exists (select 1 from storage.objects where bucket_id = 'question-media' and name = p_path);
end;
$$;
create function tests.readers(p_path text) returns text language plpgsql as $$
declare
  v text := '';
begin
  for n in 1..6 loop
    if tests.reads(n, p_path) then v := v || 'u' || n || ' '; end if;
  end loop;
  return trim(v);
end;
$$;
grant execute on all functions in schema tests to authenticated;

-- Content: 6 categories, paid questions with image media on question and answer.
insert into public.sections (id, name_ar) values ('5ec00000-0000-4000-8000-000000000011', 'Media test');
insert into public.categories (id, section_id, name_ar)
select ('ca110000-0000-4000-8000-00000000000' || n)::uuid, '5ec00000-0000-4000-8000-000000000011', 'Cat ' || n
from generate_series(1, 6) n;
insert into public.questions (category_id, kind, value, question_text, answer_text)
select c.id, 'paid', v.value, 'Q ' || v.value || ' #' || i, 'A'
from public.categories c
cross join (values (200), (400), (600)) v(value)
cross join generate_series(1, 2) i
where c.section_id = '5ec00000-0000-4000-8000-000000000011';
update public.questions q
set question_media_type = 'image', question_media_path = 'test/q-' || q.id || '.png',
    answer_media_type = 'image', answer_media_path = 'test/a-' || q.id || '.png'
from public.categories c
where c.id = q.category_id and c.section_id = '5ec00000-0000-4000-8000-000000000011';
insert into storage.objects (bucket_id, name)
select 'question-media', p
from public.questions q
join public.categories c on c.id = q.category_id
cross join lateral (values (q.question_media_path), (q.answer_media_path)) m(p)
where c.section_id = '5ec00000-0000-4000-8000-000000000011';

create function tests.cats() returns uuid[] language sql as $$
  select array(select id from public.categories
               where section_id = '5ec00000-0000-4000-8000-000000000011' order by name_ar)
$$;
grant execute on function tests.cats() to authenticated;

update public.app_settings set value = '0' where key = 'free_games_per_account';
insert into public.balance_ledger (user_id, delta, reason) values (tests.u(1), 1, 'admin'), (tests.u(6), 1, 'admin');

-- ===========================================================================
-- Start the room
-- ===========================================================================
set local role authenticated;
select tests.login(1);
insert into t values ('room', public.create_room(tests.cats(), 'Media night'));
select tests.login(3);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');
select tests.login(2);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team1');
select tests.login(4);
select public.join_room(tests.code());
select public.pick_team(tests.room(), 'team2');
select tests.login(1);
select public.update_room(tests.room(), 'Lions', 'Eagles',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend']);
select public.start_room(tests.room());

reset role;
insert into t
select 'paths', jsonb_object_agg(gq.slot::text || 'q', q.question_media_path)
             || jsonb_object_agg(gq.slot::text || 'a', q.answer_media_path)
from public.rooms r
join public.game_questions gq on gq.game_id = r.game_id
join public.questions q on q.id = gq.question_id
where r.id = tests.room();
select is((select count(*) from jsonb_object_keys((select val from t where key = 'paths'))), 72::bigint,
  'every slot of the room has question and answer media');
set local role authenticated;

-- ===========================================================================
-- Before a cell is opened: nobody, not even the owner who paid
-- ===========================================================================
select is(tests.readers(tests.path(0, 'q')), '', 'nobody reads the media of an unopened cell');
select is(tests.readers(tests.path(0, 'a')), '', 'nobody reads the answer media of an unopened cell');

-- ===========================================================================
-- Team 1 opens slot 0
-- ===========================================================================
select tests.login(1);
select public.pick_cell(tests.room(), 0);

select is(tests.readers(tests.path(0, 'q')), 'u1 u2 u3 u4', 'every room member reads the open question''s media');
select is(tests.readers(tests.path(0, 'a')), '', 'nobody reads the answer media before the reveal');
select is(tests.readers(tests.path(1, 'q')), '', 'other cells stay closed');

select tests.login(1);
select public.reveal_answer(tests.room());

select is(tests.readers(tests.path(0, 'a')), 'u1 u2 u3 u4', 'every room member reads the answer media after the reveal');
select is(tests.readers(tests.path(0, 'q')), 'u1 u2 u3 u4', 'the question media stays readable');

select tests.login(1);
select public.judge(tests.room(), 'team1');
select is(tests.readers(tests.path(0, 'a')), 'u1 u2 u3 u4', 'judged questions stay readable for the room');

-- ===========================================================================
-- Team 2 opens slot 1 and benches u2
-- ===========================================================================
select tests.login(1);
select public.pick_cell(tests.room(), 1);
select public.use_room_helper(tests.room(), 'benchPlayer', tests.u(2));

select is(tests.readers(tests.path(1, 'q')), 'u1 u3 u4', 'the benched player cannot read the question media');
select is(tests.readers(tests.path(0, 'q')), 'u1 u2 u3 u4', 'benching only covers the open question');

select tests.login(1);
select public.reveal_answer(tests.room());

select is(tests.readers(tests.path(1, 'a')), 'u1 u2 u3 u4', 'after the reveal the benched player reads the answer media too');
select is(tests.readers(tests.path(1, 'q')), 'u1 u3 u4', 'the benched player still cannot read that question''s media');

-- ===========================================================================
-- Back to the board closes the question again
-- ===========================================================================
select tests.login(1);
select public.judge(tests.room(), 'nobody');
select public.pick_cell(tests.room(), 2);
select is(tests.readers(tests.path(2, 'q')), 'u1 u2 u3 u4', 'slot 2 is open');
select tests.login(1);
select public.return_to_board(tests.room());
select is(tests.readers(tests.path(2, 'q')), '', 'back on the board nobody reads its media');

-- ===========================================================================
-- Leaving and finishing
-- ===========================================================================
select tests.login(4);
select public.leave_room(tests.room());
select is(tests.readers(tests.path(0, 'q')), 'u1 u2 u3', 'a player who left the room loses access');

select tests.login(1);
select public.finish_room(tests.room());
select is(tests.readers(tests.path(0, 'a')), 'u1 u2 u3', 'opened questions stay readable after the game ends');
select is(tests.readers(tests.path(2, 'q')), '', 'cells never opened stay closed after the game ends');

-- ===========================================================================
-- An ordinary game on the same questions still reads its own media
-- ===========================================================================
select tests.login(6);
select public.start_game(tests.cats(), 'Solo', 'A', 'B',
  array['callFriend','ambush','twoAnswers'], array['benchPlayer','bounceBack','callFriend']);
select is(tests.readers(tests.path(2, 'q')), 'u6', 'an ordinary game reads its own media, the room does not');

select * from finish();
rollback;

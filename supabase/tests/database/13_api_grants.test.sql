-- Explicit API grants (0020): the app's roles have the table privileges the
-- app relies on, whatever the project's defaults are, and new functions are
-- closed to anon / authenticated until a migration grants them.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();
set local search_path = public, extensions;

-- Tables the app reads and writes directly (RLS guards the rows).
select ok(has_table_privilege(r, 'public.' || t, 'SELECT')
          and has_table_privilege(r, 'public.' || t, 'INSERT')
          and has_table_privilege(r, 'public.' || t, 'UPDATE')
          and has_table_privilege(r, 'public.' || t, 'DELETE'),
          format('%s may select, insert, update and delete %s', r, t))
from unnest(array['app_settings', 'categories', 'packages', 'questions', 'room_answers',
                  'room_members', 'room_questions', 'rooms', 'sections']) t
cross join unnest(array['anon', 'authenticated', 'service_role']) r;

-- Tables the app only reads.
select ok(has_table_privilege(r, 'public.' || t, 'SELECT'), format('%s reads %s', r, t))
from unnest(array['balance_ledger', 'game_categories', 'game_questions', 'games', 'profiles',
                  'purchases', 'user_question_history']) t
cross join unnest(array['anon', 'authenticated']) r;

select ok(not has_table_privilege(r, 'public.' || t, p), format('%s cannot %s %s', r, p, t))
from unnest(array['balance_ledger', 'game_categories', 'game_questions', 'games', 'profiles',
                  'purchases', 'user_question_history']) t
cross join unnest(array['anon', 'authenticated']) r
cross join unnest(array['INSERT', 'DELETE']) p;

select ok(has_column_privilege('authenticated', 'public.profiles', 'first_name', 'UPDATE'),
  'a player can still rename themself');
select ok(not has_column_privilege('authenticated', 'public.profiles', 'phone', 'UPDATE'),
  'but not change the phone');

select ok(has_table_privilege('service_role', 'public.' || t, 'INSERT'), format('service_role writes %s', t))
from unnest(array['balance_ledger', 'games', 'profiles', 'purchases']) t;

select ok(has_sequence_privilege('service_role', 'public.balance_ledger_id_seq', 'USAGE'),
  'service_role uses the ledger sequence');

-- Every public function is callable by service_role.
select is((select count(*) from pg_proc p join pg_namespace n on n.oid = p.pronamespace
           where n.nspname = 'public' and not has_function_privilege('service_role', p.oid, 'EXECUTE')),
  0::bigint, 'service_role may call every public function');

-- RPC grants did not widen: anon still cannot start a game or create a room.
select ok(not has_function_privilege('anon',
  'public.start_game(uuid[], text, text, text, text[], text[], jsonb, uuid)', 'EXECUTE'), 'anon cannot start a game');
select ok(not has_function_privilege('anon',
  'public.create_room(uuid[], text, text, text, text[], text[], public.team_side)', 'EXECUTE'), 'anon cannot create a room');

-- New objects get the same defaults on every project.
create table public.grants_probe (id int primary key);
create function public.grants_probe_fn() returns int language sql as $$ select 1 $$;

select ok(has_table_privilege(r, 'public.grants_probe', 'SELECT')
          and has_table_privilege(r, 'public.grants_probe', 'INSERT')
          and has_table_privilege(r, 'public.grants_probe', 'UPDATE')
          and has_table_privilege(r, 'public.grants_probe', 'DELETE'),
          format('a new table is open to %s (RLS guards it)', r))
from unnest(array['anon', 'authenticated', 'service_role']) r;
select ok(not has_function_privilege('anon', 'public.grants_probe_fn()', 'EXECUTE'), 'a new function is closed to anon');
select ok(not has_function_privilege('authenticated', 'public.grants_probe_fn()', 'EXECUTE'),
  'a new function is closed to authenticated until a migration grants it');
select ok(has_function_privilege('service_role', 'public.grants_probe_fn()', 'EXECUTE'), 'service_role may call a new function');

select * from finish();
rollback;

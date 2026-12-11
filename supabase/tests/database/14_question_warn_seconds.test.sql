-- Question timer warning (0021): the setting the app reads.
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

set local search_path = public, extensions;

select is((select value from public.app_settings where key = 'question_warn_seconds'), '60'::jsonb,
  'the question timer turns red after 60 seconds');
select is((private.setting('question_warn_seconds'))::integer, 60,
  'private.setting reads it as a number');

set local role authenticated;
select is((select count(*)::int from public.app_settings where key = 'question_warn_seconds'), 1,
  'a signed-in player can read it');

set local role anon;
select is((select count(*)::int from public.app_settings where key = 'question_warn_seconds'), 1,
  'the app can read it before sign-in');

select * from finish();
rollback;

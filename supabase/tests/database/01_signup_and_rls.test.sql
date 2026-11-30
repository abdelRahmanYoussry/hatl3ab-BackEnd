-- Sign-up trigger, phone uniqueness, and Row Level Security.
-- Run: npm run db:test   (needs `npm run db:start` first; uses the seed data)
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

-- ---------------------------------------------------------------------------
-- Sign-up
-- ---------------------------------------------------------------------------
insert into auth.users (id, email, raw_user_meta_data) values (
  '11111111-1111-4111-8111-111111111111', 'a@test.local',
  '{"first_name":"Ali","last_name":"Hassan","country_code":"20","phone":"0100 123 4567",
    "birth_date":"1995-05-01","terms_accepted":true}');

select is(
  (select country_code || ' ' || phone from public.profiles
   where id = '11111111-1111-4111-8111-111111111111'),
  '+20 1001234567',
  'profile is created on sign-up with a normalized phone');

select throws_ok(
  $$insert into auth.users (id, email, raw_user_meta_data) values (
      '22222222-2222-4222-8222-222222222222', 'dup@test.local',
      '{"first_name":"X","last_name":"Y","country_code":"+20","phone":"1001234567",
        "birth_date":"1990-01-01","terms_accepted":true}')$$,
  '23505', null,
  'the same phone cannot sign up twice');

select throws_ok(
  $$insert into auth.users (id, email, raw_user_meta_data) values (
      '33333333-3333-4333-8333-333333333333', 'noterms@test.local',
      '{"first_name":"X","last_name":"Y","country_code":"+20","phone":"1112223333",
        "birth_date":"1990-01-01","terms_accepted":false}')$$,
  'P0001', 'terms_not_accepted',
  'sign-up without accepting the terms is rejected');

select throws_ok(
  $$insert into auth.users (id, email, raw_user_meta_data) values (
      '44444444-4444-4444-8444-444444444444', 'future@test.local',
      '{"first_name":"X","last_name":"Y","country_code":"+20","phone":"1112224444",
        "birth_date":"2999-01-01","terms_accepted":true}')$$,
  'P0001', 'invalid_birth_date',
  'a birth date in the future is rejected');

select is(public.is_phone_available('+20', '01001234567'), false, 'used phone is not available');
select is(public.is_phone_available('+20', '01112223333'), true,  'unused phone is available');

-- Second user for cross-user checks.
insert into auth.users (id, email, raw_user_meta_data) values (
  '55555555-5555-4555-8555-555555555555', 'b@test.local',
  '{"first_name":"Mona","last_name":"Adel","country_code":"+20","phone":"1205556666",
    "birth_date":"1998-02-02","terms_accepted":true}');

-- ---------------------------------------------------------------------------
-- Content rules
-- ---------------------------------------------------------------------------
select throws_ok(
  $$insert into public.questions (category_id, kind, value, question_text)
    select id, 'paid', 200, 'No answer?' from public.categories limit 1$$,
  '23502', null,
  'a question cannot be saved without an answer');

select throws_ok(
  $$insert into public.questions (category_id, kind, value, question_text, answer_text)
    select id, 'paid', 200, 'Blank answer?', '   ' from public.categories limit 1$$,
  '23514', null,
  'a blank answer is rejected');

select lives_ok(
  $$insert into public.questions (category_id, kind, value, question_text, answer_text)
    select id, 'paid', 200, 'Q?', 'A' from public.categories limit 1$$,
  'a question with an answer is saved');

-- ---------------------------------------------------------------------------
-- Signed out (anon)
-- ---------------------------------------------------------------------------
set local role anon;
set local request.jwt.claims = '{"role":"anon"}';

select ok((select count(*) from public.categories) > 0, 'anon can browse categories');
select is((select count(*) from public.questions),        0::bigint, 'anon cannot read questions or answers');
select ok((select count(*) from public.packages) = 3,     'anon can read packages');
select is((select count(*) from public.profiles),         0::bigint, 'anon cannot read profiles');

-- ---------------------------------------------------------------------------
-- Signed in as user A
-- ---------------------------------------------------------------------------
reset role;
set local role authenticated;
set local request.jwt.claims = '{"sub":"11111111-1111-4111-8111-111111111111","role":"authenticated"}';

select is((select count(*) from public.questions),        0::bigint, 'users cannot read questions or answers');
select is((select count(*) from public.profiles),         1::bigint, 'users see only their own profile');

select lives_ok(
  $$update public.profiles set first_name = 'Aly' where id = '11111111-1111-4111-8111-111111111111'$$,
  'users can rename themselves');

select throws_ok(
  $$update public.profiles set role = 'admin' where id = '11111111-1111-4111-8111-111111111111'$$,
  '42501', null,
  'users cannot make themselves admin');

select throws_ok(
  $$insert into public.balance_ledger (user_id, delta, reason)
    values ('11111111-1111-4111-8111-111111111111', 100, 'admin')$$,
  '42501', null,
  'users cannot credit their own balance');

select throws_ok(
  $$select public.credit_purchase('11111111-1111-4111-8111-111111111111', 'ios',
      'hatl3ab.games.3', 'fake-tx', null)$$,
  '42501', null,
  'users cannot call credit_purchase');

select throws_ok(
  $$select public.admin_dashboard()$$,
  'P0001', 'forbidden',
  'non-admins cannot open the dashboard');

-- ---------------------------------------------------------------------------
-- Admin
-- ---------------------------------------------------------------------------
reset role;
update public.profiles set role = 'admin' where id = '55555555-5555-4555-8555-555555555555';
set local role authenticated;
set local request.jwt.claims = '{"sub":"55555555-5555-4555-8555-555555555555","role":"authenticated"}';

select ok((select count(*) from public.questions) > 0, 'admins read the question bank');
select ok((select count(*) from public.profiles) >= 2,  'admins read all profiles');
select lives_ok($$select public.admin_dashboard()$$,    'admins open the dashboard');

select * from finish();
rollback;

-- Refunds and the real balance (0013).
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

insert into public.packages (games_count, ios_product_id, android_product_id, price_amount, currency, sort)
values (3, 'test.refund.3', 'test_refund_3', 1, 'EGP', 99);

insert into auth.users (id, email, raw_user_meta_data) values
  ('dddddddd-dddd-4ddd-8ddd-dddddddddddd', 'refund@test.local',
   '{"first_name":"Rana","last_name":"Adel","country_code":"+20","phone":"1007770000",
     "birth_date":"1992-02-02","terms_accepted":true}');

-- Buys 3 games (server side, as verify-purchase does).
set local role service_role;
select is((public.credit_purchase('dddddddd-dddd-4ddd-8ddd-dddddddddddd', 'android', 'test_refund_3', 'refund-tx-1')
          ->> 'balance')::int, 3, 'a 3-games purchase gives 3');

-- Plays 1 paid game (the ledger row start_game writes).
reset role;
insert into public.balance_ledger (user_id, delta, reason)
values ('dddddddd-dddd-4ddd-8ddd-dddddddddddd', -1, 'game_start');

-- Refunds the purchase: all 3 games are removed.
set local role service_role;
select is((public.refund_purchase('refund-tx-1') ->> 'refunded')::boolean, true, 'the purchase is refunded');
select throws_ok($$select public.refund_purchase('refund-tx-1')$$, 'P0001', 'purchase_not_found',
  'the same purchase cannot be refunded twice');

set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","role":"authenticated"}';
select is((public.get_balance() ->> 'paid_games')::int, -1,
  'after refunding a purchase with a played game, the balance shows -1 (not 0)');

-- Buying 1 game pays the debt first.
set local role service_role;
select is((public.credit_purchase('dddddddd-dddd-4ddd-8ddd-dddddddddddd', 'android', 'test_refund_3', 'refund-tx-2')
          ->> 'balance')::int, 2, 'the next 3-games purchase leaves 2 (3 - 1 owed)');

set local role authenticated;
set local request.jwt.claims = '{"sub":"dddddddd-dddd-4ddd-8ddd-dddddddddddd","role":"authenticated"}';
select is((public.get_balance() ->> 'paid_games')::int, 2, 'get_balance agrees');

select * from finish();
rollback;

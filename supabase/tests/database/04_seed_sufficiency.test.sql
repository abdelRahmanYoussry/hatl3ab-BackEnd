-- The local seed must support full games: at least `categories_per_game`
-- active categories that each have enough paid questions for 2 games per tier,
-- the fixed free questions (questions_per_value per tier) and one preview.
-- Runs against the seeded local database (npm run db:reset).
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create temp view ready_categories as
select c.id
from public.categories c
join public.sections s on s.id = c.section_id and s.is_active
where c.is_active
  and (select bool_and(
         (select count(*) from public.questions q
          where q.category_id = c.id and q.is_active and q.kind = 'paid' and q.value = v.value)
           >= 2 * (private.setting('questions_per_value'))::int
         and
         (select count(*) from public.questions q
          where q.category_id = c.id and q.is_active and q.kind = 'free' and q.value = v.value)
           >= (private.setting('questions_per_value'))::int)
       from unnest(private.int_array_setting('point_values')) as v(value))
  and exists (select 1 from public.questions q
              where q.category_id = c.id and q.is_active and q.kind = 'preview');

select cmp_ok(
  (select count(*)::int from ready_categories), '>=',
  (private.setting('categories_per_game'))::int,
  'enough categories with 2 paid games, a free game and a preview per category');

select is(
  (select count(*) from public.packages where is_active), 3::bigint,
  'the 3 game packages are seeded');

select * from finish();
rollback;

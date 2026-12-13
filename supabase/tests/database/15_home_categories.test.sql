-- Home carousel (0022): categories.home_sort, the settings and home_categories().
begin;
create extension if not exists pgtap with schema extensions;
select no_plan();

create schema tests;
grant usage on schema tests to service_role, anon;
create table tests.t (key text primary key, val jsonb);
grant all on tests.t to service_role, anon;
set local search_path = tests, public, extensions;

-- Only this test's categories are visible.
update public.categories set is_active = false;

-- ---------------------------------------------------------------------------
-- The settings
-- ---------------------------------------------------------------------------
select is((private.setting('home_categories_count'))::integer, 6, 'the carousel shows 6 cards');
select is((private.setting('new_category_days'))::integer, 14, 'the «جديد» badge lasts 14 days');

-- ---------------------------------------------------------------------------
-- The sheet sends home_sort
-- ---------------------------------------------------------------------------
set local role service_role;
insert into t values ('pub', public.content_publish($json${
  "sections":   [{"row": 2, "code": "SEC-0801", "name_ar": "قسم الرئيسية", "is_active": true},
                 {"row": 3, "code": "SEC-0802", "name_ar": "قسم مقفول", "is_active": false}],
  "categories": [
    {"row": 2, "code": "CAT-0801", "section_code": "SEC-0801", "name_ar": "أ", "is_active": true, "home_sort": ""},
    {"row": 3, "code": "CAT-0802", "section_code": "SEC-0801", "name_ar": "ب", "is_active": true, "home_sort": ""},
    {"row": 4, "code": "CAT-0803", "section_code": "SEC-0801", "name_ar": "ج", "is_active": true, "home_sort": ""},
    {"row": 5, "code": "CAT-0804", "section_code": "SEC-0801", "name_ar": "د", "is_active": true, "home_sort": ""},
    {"row": 6, "code": "CAT-0805", "section_code": "SEC-0801", "name_ar": "هـ", "is_active": true, "home_sort": ""},
    {"row": 7, "code": "CAT-0806", "section_code": "SEC-0801", "name_ar": "و", "is_active": true, "home_sort": ""},
    {"row": 8, "code": "CAT-0807", "section_code": "SEC-0801", "name_ar": "ز", "is_active": true, "home_sort": "2"},
    {"row": 9, "code": "CAT-0808", "section_code": "SEC-0801", "name_ar": "ح", "is_active": true, "home_sort": "1"},
    {"row": 10, "code": "CAT-0809", "section_code": "SEC-0801", "name_ar": "مقفولة", "is_active": false, "home_sort": "3"},
    {"row": 11, "code": "CAT-0810", "section_code": "SEC-0802", "name_ar": "قسمها مقفول", "is_active": true, "home_sort": "4"},
    {"row": 12, "code": "CAT-0811", "section_code": "SEC-0801", "name_ar": "سالب", "is_active": true, "home_sort": "-1"}
  ]}$json$));
reset role;

select is((select home_sort from public.categories where code = 'CAT-0808'), 1, 'a number becomes home_sort');
select is((select home_sort from public.categories where code = 'CAT-0801'), null, 'an empty cell means not chosen');
select is((select count(*)::int from tests.t, jsonb_array_elements(val -> 'errors') e
           where key = 'pub' and e ->> 'code' = 'CAT-0811'), 1, 'a negative place is rejected');

-- Ages: CAT-0801 is the oldest, CAT-0806 the newest of the unchosen ones.
update public.categories c set created_at = now() - make_interval(days => x.age)
from (values ('CAT-0801', 40), ('CAT-0802', 30), ('CAT-0803', 20),
             ('CAT-0804', 3), ('CAT-0805', 2), ('CAT-0806', 1),
             ('CAT-0807', 60), ('CAT-0808', 50)) x(code, age)
where c.code = x.code;

-- ---------------------------------------------------------------------------
-- home_categories(), signed out
-- ---------------------------------------------------------------------------
set local role anon;
insert into t values ('home', public.home_categories());
reset role;

create function tests.codes(p_key text) returns text[] language sql as $$
  select array_agg(e ->> 'code' order by ord)
  from tests.t, jsonb_array_elements(val) with ordinality as x(e, ord)
  where key = p_key
$$;

select is(tests.codes('home'),
  array['CAT-0808', 'CAT-0807', 'CAT-0806', 'CAT-0805', 'CAT-0804', 'CAT-0803'],
  'chosen first by place, then the newest fill the rest, 6 cards, works signed out');
select is((select count(*)::int from t, jsonb_array_elements(val) e
           where key = 'home' and e ->> 'code' in ('CAT-0809', 'CAT-0810')), 0,
  'inactive categories and categories of inactive sections never show, even when chosen');
select is((select e -> 'is_new' from t, jsonb_array_elements(val) e
           where key = 'home' and e ->> 'code' = 'CAT-0804'), 'true'::jsonb, 'added 3 days ago: new');
select is((select e -> 'is_new' from t, jsonb_array_elements(val) e
           where key = 'home' and e ->> 'code' = 'CAT-0803'), 'false'::jsonb, 'added 20 days ago: not new');
select is((select e -> 'home_sort' from t, jsonb_array_elements(val) e
           where key = 'home' and e ->> 'code' = 'CAT-0808'), '1'::jsonb, 'the card carries its place');
select ok((select e ? 'name_franco' and e ? 'image_path' and e ? 'mode' from t, jsonb_array_elements(val) e
           where key = 'home' and e ->> 'code' = 'CAT-0808'), 'the card has the name, image and mode');

-- ---------------------------------------------------------------------------
-- The numbers come from the settings
-- ---------------------------------------------------------------------------
update public.app_settings set value = '3' where key = 'home_categories_count';
select is(jsonb_array_length(public.home_categories()), 3, 'fewer cards when the setting says so');
update public.app_settings set value = '1' where key = 'new_category_days';
select is((select count(*)::int from jsonb_array_elements(public.home_categories()) e
           where (e ->> 'is_new')::boolean), 0, 'no badge when the window is shorter than every age');

select * from finish();
rollback;

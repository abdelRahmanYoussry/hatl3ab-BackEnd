-- =============================================================================
-- 0003 Content: sections -> categories -> questions (+ answers kept apart),
-- and app_settings (server-side game config, editable from the admin panel).
-- Content is Arabic; section/category names also have an optional English name.
-- Rows are never hard-deleted once played: use is_active = false instead.
-- =============================================================================

-- -----------------------------------------------------------------------------
-- app_settings: key/value config read by the app and by the RPCs.
-- -----------------------------------------------------------------------------
create table public.app_settings (
  key         text primary key,
  value       jsonb not null,
  description text,
  updated_at  timestamptz not null default now()
);

create trigger app_settings_set_updated_at
  before update on public.app_settings
  for each row execute function private.set_updated_at();

insert into public.app_settings (key, value, description) values
  ('categories_per_game',       '6',                 'Categories chosen per game.'),
  ('point_values',              '[200, 400, 600]',   'Point tiers inside every category (ascending).'),
  ('questions_per_value',       '2',                 'Questions per point tier per category in one game.'),
  ('free_games_per_account',    '1',                 'Free games per person (tracked by email/phone hash, survives account deletion).'),
  ('exhausted_category_policy', '"recycle_oldest"',  'OPEN QUESTION. When a user has played every paid question of a tier: "recycle_oldest" reuses the oldest played ones, "lock" blocks the category.'),
  ('helpers_per_team',          '3',                 'Helpers each team picks before the game.'),
  ('available_helpers',         '["callFriend", "ambush", "twoAnswers", "benchPlayer", "bounceBack"]', 'Helper ids the app may offer (names live in app translations).'),
  ('call_friend_seconds',       '60',                'Call-a-friend countdown.'),
  ('score_step',                '100',               'Manual +/- step on the scoreboard.'),
  ('allow_negative_score',      'true',              'Whether scores may go below zero.'),
  ('starting_team',             '"team1"',           'Team that plays first.'),
  ('split_players_min',         '2',                 '"Split the teams" minimum players.'),
  ('split_players_max',         '20',                '"Split the teams" maximum players.');

-- Typed reader used inside RPCs.
create or replace function private.setting(p_key text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select s.value from public.app_settings s where s.key = p_key;
$$;

-- -----------------------------------------------------------------------------
-- sections
-- -----------------------------------------------------------------------------
create table public.sections (
  id         uuid primary key default gen_random_uuid(),
  name_ar    text not null check (char_length(btrim(name_ar)) > 0),
  name_en    text,
  sort       integer not null default 0,
  is_active  boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create trigger sections_set_updated_at
  before update on public.sections
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
-- categories
-- -----------------------------------------------------------------------------
create table public.categories (
  id             uuid primary key default gen_random_uuid(),
  section_id     uuid not null references public.sections (id) on delete restrict,
  name_ar        text not null check (char_length(btrim(name_ar)) > 0),
  name_en        text,
  description_ar text,
  description_en text,
  -- Object path inside the public `category-images` bucket.
  image_path     text,
  sort           integer not null default 0,
  is_active      boolean not null default true,
  created_at     timestamptz not null default now(),
  updated_at     timestamptz not null default now()
);

create index categories_section_id_idx on public.categories (section_id);

create trigger categories_set_updated_at
  before update on public.categories
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
-- questions (no answer here, see question_answers)
-- -----------------------------------------------------------------------------
create table public.questions (
  id                  uuid primary key default gen_random_uuid(),
  category_id         uuid not null references public.categories (id) on delete restrict,
  kind                public.question_kind not null default 'paid',
  -- Points tier. Null only for the preview question.
  value               integer check (value > 0),
  question_text       text not null check (char_length(btrim(question_text)) > 0),
  -- Object path inside the private `question-media` bucket.
  question_media_path text,
  question_media_type public.media_type not null default 'none',
  is_active           boolean not null default true,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  constraint questions_value_matches_kind
    check ((kind = 'preview') = (value is null)),
  constraint questions_media_consistent
    check ((question_media_type = 'none') = (question_media_path is null))
);

comment on table public.questions is
  'Question bank. Not readable by app users directly; delivered via start_game / get_game / get_preview.';

create index questions_pick_idx
  on public.questions (category_id, kind, value)
  where is_active;

-- At most one active preview question per category.
create unique index questions_one_preview_per_category
  on public.questions (category_id)
  where kind = 'preview' and is_active;

create trigger questions_set_updated_at
  before update on public.questions
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
-- question_answers (1:1). Kept apart so the bank of answers can't be scraped.
-- -----------------------------------------------------------------------------
create table public.question_answers (
  question_id       uuid primary key references public.questions (id) on delete cascade,
  answer_text       text not null check (char_length(btrim(answer_text)) > 0),
  answer_media_path text,
  answer_media_type public.media_type not null default 'none',
  updated_at        timestamptz not null default now(),
  constraint answers_media_consistent
    check ((answer_media_type = 'none') = (answer_media_path is null))
);

create trigger question_answers_set_updated_at
  before update on public.question_answers
  for each row execute function private.set_updated_at();

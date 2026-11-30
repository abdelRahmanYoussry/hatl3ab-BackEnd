-- =============================================================================
-- 0004 Games: games, their 6 categories, their 36 board slots, the per-user
-- question history (no repeats), and the free-game claims.
--
-- The app is offline-first: it plays the game locally and syncs snapshots
-- through public.save_game_progress. App users never write these tables
-- directly (no INSERT/UPDATE/DELETE policies); RPCs do it.
-- =============================================================================

create table public.games (
  id          uuid primary key default gen_random_uuid(),
  user_id     uuid not null references public.profiles (id) on delete cascade,
  name        text not null check (char_length(btrim(name)) between 1 and 60),
  team1_name  text not null check (char_length(btrim(team1_name)) between 1 and 40),
  team2_name  text not null check (char_length(btrim(team2_name)) between 1 and 40),
  team1_score integer not null default 0,
  team2_score integer not null default 0,
  turn        public.team_side not null default 'team1',
  status      public.game_status not null default 'active',
  is_free     boolean not null default false,
  -- Opaque client snapshot: chosen/used helpers, active question, players...
  state       jsonb not null default '{}'::jsonb,
  -- Set when created from "Play again" on a finished game.
  replay_of   uuid references public.games (id) on delete set null,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now(),
  finished_at timestamptz,
  constraint games_finished_at_matches_status
    check ((status = 'finished') = (finished_at is not null))
);

create index games_user_created_idx on public.games (user_id, created_at desc);
create index games_created_idx on public.games (created_at);

create trigger games_set_updated_at
  before update on public.games
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
create table public.game_categories (
  game_id     uuid not null references public.games (id) on delete cascade,
  position    smallint not null check (position >= 0),
  category_id uuid not null references public.categories (id) on delete restrict,
  primary key (game_id, position),
  constraint game_categories_unique_category unique (game_id, category_id)
);

create index game_categories_category_idx on public.game_categories (category_id);

-- -----------------------------------------------------------------------------
-- One row per board cell. slot = position * cells_per_category + index.
create table public.game_questions (
  game_id     uuid not null references public.games (id) on delete cascade,
  slot        smallint not null check (slot >= 0),
  category_id uuid not null references public.categories (id) on delete restrict,
  question_id uuid not null references public.questions (id) on delete restrict,
  value       integer not null check (value > 0),
  answered_by public.answered_by,
  played_at   timestamptz,
  primary key (game_id, slot),
  constraint game_questions_unique_question unique (game_id, question_id)
);

create index game_questions_question_idx on public.game_questions (question_id);

-- -----------------------------------------------------------------------------
-- Paid questions a user has received. Drives "no repeats" and "N plays left".
-- (Provisional rule: a question counts as played when the game starts.)
create table public.user_question_history (
  user_id     uuid not null references public.profiles (id) on delete cascade,
  question_id uuid not null references public.questions (id) on delete restrict,
  game_id     uuid references public.games (id) on delete set null,
  played_at   timestamptz not null default now(),
  primary key (user_id, question_id)
);

create index user_question_history_question_idx on public.user_question_history (question_id);

-- -----------------------------------------------------------------------------
-- Free-game claims, keyed by SHA-256 of the normalized email and phone, so a
-- deleted-then-recreated account does not get another free game.
-- No raw PII is stored. Not exposed through the API (private schema).
create table private.free_game_claims (
  id         bigint generated always as identity primary key,
  email_hash text not null,
  phone_hash text not null,
  user_id    uuid references public.profiles (id) on delete set null,
  game_id    uuid references public.games (id) on delete set null,
  claimed_at timestamptz not null default now()
);

create index free_game_claims_email_idx on private.free_game_claims (email_hash);
create index free_game_claims_phone_idx on private.free_game_claims (phone_hash);

create or replace function private.identity_hash(p_value text)
returns text
language sql
immutable
set search_path = ''
as $$
  select encode(extensions.digest(lower(btrim(p_value)), 'sha256'), 'hex');
$$;

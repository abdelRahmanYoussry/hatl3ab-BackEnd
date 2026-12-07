-- Explicit API grants.
--
-- Supabase projects made before late 2026 (hatl3ab-dev, the local stack) give
-- anon, authenticated and service_role full table privileges by default, and
-- the earlier migrations relied on that. Newer projects (hatl3ab-prod) give
-- them none, so on prod the app got "permission denied" on every table.
--
-- This states the privileges dev has, table by table, so every project ends up
-- the same. Row Level Security still decides who sees which rows. On dev and
-- locally it changes nothing.

-- ---------------------------------------------------------------------------
-- Tables the app reads and writes directly (RLS policies guard the rows).
-- ---------------------------------------------------------------------------
grant select, insert, update, delete on
  public.app_settings,
  public.categories,
  public.packages,
  public.questions,
  public.room_answers,
  public.room_members,
  public.room_questions,
  public.rooms,
  public.sections
to anon, authenticated, service_role;

-- ---------------------------------------------------------------------------
-- Tables the app only reads; writes go through SECURITY DEFINER functions
-- (0006 revoked insert/update/delete from anon and authenticated).
-- profiles keeps its column grant from 0006: update (first_name, last_name).
-- ---------------------------------------------------------------------------
grant select on
  public.balance_ledger,
  public.game_categories,
  public.game_questions,
  public.games,
  public.profiles,
  public.purchases,
  public.user_question_history
to anon, authenticated;

grant select, insert, update, delete on
  public.balance_ledger,
  public.game_categories,
  public.game_questions,
  public.games,
  public.profiles,
  public.purchases,
  public.user_question_history
to service_role;

grant usage, select, update on sequence public.balance_ledger_id_seq to anon, authenticated, service_role;

-- The server role may call every public function, as on dev. anon and
-- authenticated keep only the explicit grants of each migration.
grant execute on all functions in schema public to service_role;

-- ---------------------------------------------------------------------------
-- From now on, the same defaults everywhere:
--   tables and sequences: the API roles get access (RLS guards the rows);
--   functions: only service_role; every RPC grants anon / authenticated itself,
--   so a forgotten grant fails in the tests and CI, not first on prod.
-- ---------------------------------------------------------------------------
alter default privileges for role postgres in schema public
  grant select, insert, update, delete on tables to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant usage, select, update on sequences to anon, authenticated, service_role;
alter default privileges for role postgres in schema public
  grant execute on functions to service_role;
alter default privileges for role postgres in schema public
  revoke execute on functions from anon, authenticated;
-- Postgres gives every new function to PUBLIC unless the global default says
-- otherwise (a schema default can only add); hatl3ab-prod already has this.
alter default privileges for role postgres
  revoke execute on functions from public;

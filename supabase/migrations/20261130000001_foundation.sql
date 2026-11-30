-- =============================================================================
-- 0001 Foundation: private schema, shared enums, and generic helpers.
--
-- The `private` schema is NOT exposed through the Supabase REST API, so
-- internal helpers and sensitive tables live there.
-- =============================================================================

create schema if not exists private;
revoke all on schema private from public, anon, authenticated;

-- Functions in `private` are never executable by API roles unless a later
-- migration grants a specific one (e.g. private.is_admin for RLS policies).
alter default privileges in schema private revoke execute on functions from public;
alter default privileges in schema private revoke execute on functions from anon, authenticated;

-- pgcrypto (digest) ships in the `extensions` schema on Supabase.
create extension if not exists pgcrypto with schema extensions;

-- -----------------------------------------------------------------------------
-- Enums
-- -----------------------------------------------------------------------------
create type public.user_role as enum ('user', 'admin');

-- paid    : the normal question bank, never repeated per user.
-- free    : fixed questions used by every user's free game.
-- preview : one fixed sample question per category ("try it").
create type public.question_kind as enum ('paid', 'free', 'preview');

create type public.media_type as enum ('none', 'image', 'video', 'audio');

create type public.team_side as enum ('team1', 'team2');

create type public.answered_by as enum ('team1', 'team2', 'nobody');

create type public.game_status as enum ('active', 'finished');

create type public.store_platform as enum ('ios', 'android');

create type public.purchase_status as enum ('verified', 'refunded');

create type public.ledger_reason as enum ('purchase', 'game_start', 'admin', 'refund');

-- -----------------------------------------------------------------------------
-- Generic trigger: keep `updated_at` current.
-- -----------------------------------------------------------------------------
create or replace function private.set_updated_at()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;

-- -----------------------------------------------------------------------------
-- Raise a client-facing error with a stable machine-readable code.
-- The app switches on the message (e.g. 'insufficient_balance'),
-- never on free text.
-- -----------------------------------------------------------------------------
create or replace function private.fail(p_code text, p_detail text default null)
returns void
language plpgsql
set search_path = ''
as $$
begin
  raise exception using
    errcode = 'P0001',
    message = p_code,
    detail  = coalesce(p_detail, p_code);
end;
$$;

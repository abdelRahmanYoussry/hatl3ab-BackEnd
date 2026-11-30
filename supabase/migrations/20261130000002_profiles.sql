-- =============================================================================
-- 0002 Profiles: one row per auth user, created automatically on sign-up.
--
-- Sign-up flow (app side):
--   1. call public.is_phone_available(country_code, phone)  -> friendly error
--   2. supabase.auth.signUp(email, password, data: {
--        first_name, last_name, country_code, phone,
--        birth_date: 'YYYY-MM-DD', terms_accepted: true })
--   3. the user confirms the email link, then signs in.
-- If the metadata is invalid, the trigger below aborts the sign-up.
-- =============================================================================

create table public.profiles (
  id                uuid primary key references auth.users (id) on delete cascade,
  first_name        text not null check (char_length(btrim(first_name)) between 1 and 50),
  last_name         text not null check (char_length(btrim(last_name)) between 1 and 50),
  -- '+20' style, normalized by private.normalize_country_code().
  country_code      text not null check (country_code ~ '^\+[0-9]{1,4}$'),
  -- National number, digits only, no leading zeros (normalized).
  phone             text not null check (phone ~ '^[1-9][0-9]{3,14}$'),
  birth_date        date not null check (birth_date >= date '1900-01-01'),
  role              public.user_role not null default 'user',
  terms_accepted_at timestamptz not null,
  created_at        timestamptz not null default now(),
  updated_at        timestamptz not null default now(),
  constraint profiles_phone_unique unique (country_code, phone)
);

comment on table public.profiles is 'App user profile; 1:1 with auth.users. Phone is unique.';

create trigger profiles_set_updated_at
  before update on public.profiles
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
-- Normalization helpers (shared by the trigger and is_phone_available).
-- -----------------------------------------------------------------------------
create or replace function private.normalize_country_code(p_value text)
returns text
language sql
immutable
set search_path = ''
as $$
  select '+' || regexp_replace(coalesce(p_value, ''), '[^0-9]', '', 'g');
$$;

create or replace function private.normalize_phone(p_value text)
returns text
language sql
immutable
set search_path = ''
as $$
  -- digits only, then drop leading zeros: '0100 123 4567' -> '1001234567'
  select regexp_replace(regexp_replace(coalesce(p_value, ''), '[^0-9]', '', 'g'), '^0+', '');
$$;

-- -----------------------------------------------------------------------------
-- Create the profile when a user signs up.
-- -----------------------------------------------------------------------------
create or replace function private.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_meta       jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
  v_birth_date date;
begin
  if coalesce((v_meta ->> 'terms_accepted')::boolean, false) is not true then
    perform private.fail('terms_not_accepted');
  end if;

  begin
    v_birth_date := (v_meta ->> 'birth_date')::date;
  exception when others then
    perform private.fail('invalid_birth_date');
  end;

  if v_birth_date is null or v_birth_date > current_date then
    perform private.fail('invalid_birth_date');
  end if;

  insert into public.profiles (
    id, first_name, last_name, country_code, phone, birth_date, terms_accepted_at
  ) values (
    new.id,
    btrim(v_meta ->> 'first_name'),
    btrim(v_meta ->> 'last_name'),
    private.normalize_country_code(v_meta ->> 'country_code'),
    private.normalize_phone(v_meta ->> 'phone'),
    v_birth_date,
    now()
  );

  return new;
end;
$$;

create trigger on_auth_user_created
  after insert on auth.users
  for each row execute function private.handle_new_user();

-- -----------------------------------------------------------------------------
-- Role check used by RLS policies everywhere.
-- -----------------------------------------------------------------------------
create or replace function private.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.profiles p
    where p.id = (select auth.uid()) and p.role = 'admin'
  );
$$;

grant usage on schema private to anon, authenticated;
grant execute on function private.is_admin() to anon, authenticated;

-- -----------------------------------------------------------------------------
-- Public RPC: lets the sign-up form show "phone already used" before submit.
-- -----------------------------------------------------------------------------
create or replace function public.is_phone_available(p_country_code text, p_phone text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select not exists (
    select 1 from public.profiles p
    where p.country_code = private.normalize_country_code(p_country_code)
      and p.phone = private.normalize_phone(p_phone)
  );
$$;

revoke execute on function public.is_phone_available(text, text) from public;
grant execute on function public.is_phone_available(text, text) to anon, authenticated;

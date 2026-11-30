-- =============================================================================
-- 0005 Billing: store packages, verified purchases, and the balance ledger.
--
-- Balance = sum(balance_ledger.delta) for the user. Rows are only appended,
-- never edited, so every change in balance is traceable.
-- Purchases are written ONLY by the verify-purchase edge function (service
-- role) after the store confirms the receipt; the app never credits itself.
-- =============================================================================

create table public.packages (
  id                 uuid primary key default gen_random_uuid(),
  games_count        integer not null check (games_count > 0),
  ios_product_id     text unique,
  android_product_id text unique,
  -- Reference price for display/dashboard only. Real prices come from the stores.
  price_amount       numeric(10, 2) not null check (price_amount >= 0),
  currency           text not null default 'EGP' check (currency ~ '^[A-Z]{3}$'),
  sort               integer not null default 0,
  is_active          boolean not null default true,
  created_at         timestamptz not null default now(),
  updated_at         timestamptz not null default now()
);

create trigger packages_set_updated_at
  before update on public.packages
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
-- Kept after account deletion (user_id becomes null) for revenue reporting.
create table public.purchases (
  id                   uuid primary key default gen_random_uuid(),
  user_id              uuid references public.profiles (id) on delete set null,
  package_id           uuid references public.packages (id) on delete set null,
  platform             public.store_platform not null,
  product_id           text not null,
  -- Apple transactionId / Google orderId. Unique = a receipt credits once.
  store_transaction_id text not null unique,
  games_count          integer not null check (games_count > 0),
  price_amount         numeric(10, 2),
  currency             text,
  status               public.purchase_status not null default 'verified',
  raw_receipt          jsonb,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now()
);

create index purchases_user_idx on public.purchases (user_id, created_at desc);
create index purchases_created_idx on public.purchases (created_at);

create trigger purchases_set_updated_at
  before update on public.purchases
  for each row execute function private.set_updated_at();

-- -----------------------------------------------------------------------------
create table public.balance_ledger (
  id         bigint generated always as identity primary key,
  user_id    uuid not null references public.profiles (id) on delete cascade,
  delta      integer not null check (delta <> 0),
  reason     public.ledger_reason not null,
  -- purchase id, game id, ... depending on reason.
  ref_id     uuid,
  note       text,
  created_by uuid references public.profiles (id) on delete set null,
  created_at timestamptz not null default now()
);

create index balance_ledger_user_idx on public.balance_ledger (user_id);

create or replace function private.balance_of(p_user_id uuid)
returns integer
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(sum(l.delta), 0)::integer
  from public.balance_ledger l
  where l.user_id = p_user_id;
$$;

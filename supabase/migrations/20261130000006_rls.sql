-- =============================================================================
-- 0006 Row Level Security on every public table.
--
-- Summary
--   content (sections, categories, app_settings, packages): anyone reads active
--     rows (the category picker works before sign-in); admins write.
--   questions, question_answers: admins only. App users get them via RPCs.
--   profiles: own row (names editable); admins read all.
--   games, game_*, history, ledger, purchases: own rows read-only; RPCs write.
-- =============================================================================

alter table public.app_settings          enable row level security;
alter table public.sections              enable row level security;
alter table public.categories            enable row level security;
alter table public.questions             enable row level security;
alter table public.question_answers      enable row level security;
alter table public.profiles              enable row level security;
alter table public.games                 enable row level security;
alter table public.game_categories       enable row level security;
alter table public.game_questions        enable row level security;
alter table public.user_question_history enable row level security;
alter table public.packages              enable row level security;
alter table public.purchases             enable row level security;
alter table public.balance_ledger        enable row level security;

-- -----------------------------------------------------------------------------
-- app_settings
-- -----------------------------------------------------------------------------
create policy "settings: anyone reads"
  on public.app_settings for select
  to anon, authenticated
  using (true);

create policy "settings: admin writes"
  on public.app_settings for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

-- -----------------------------------------------------------------------------
-- sections / categories
-- -----------------------------------------------------------------------------
create policy "sections: read active, admin reads all"
  on public.sections for select
  to anon, authenticated
  using (is_active or (select private.is_admin()));

create policy "sections: admin writes"
  on public.sections for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

create policy "categories: read active, admin reads all"
  on public.categories for select
  to anon, authenticated
  using (is_active or (select private.is_admin()));

create policy "categories: admin writes"
  on public.categories for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

-- -----------------------------------------------------------------------------
-- questions / answers: admin only
-- -----------------------------------------------------------------------------
create policy "questions: admin only"
  on public.questions for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

create policy "answers: admin only"
  on public.question_answers for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

-- -----------------------------------------------------------------------------
-- profiles
-- -----------------------------------------------------------------------------
create policy "profiles: read own, admin reads all"
  on public.profiles for select
  to authenticated
  using (id = (select auth.uid()) or (select private.is_admin()));

create policy "profiles: update own"
  on public.profiles for update
  to authenticated
  using (id = (select auth.uid()))
  with check (id = (select auth.uid()));

-- Users may only change their names; phone/role/etc. change through RPCs.
revoke insert, update, delete on public.profiles from anon, authenticated;
grant update (first_name, last_name) on public.profiles to authenticated;

-- -----------------------------------------------------------------------------
-- games and children: read own (admins read all), no direct writes
-- -----------------------------------------------------------------------------
create policy "games: read own, admin reads all"
  on public.games for select
  to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()));

create policy "game_categories: read own, admin reads all"
  on public.game_categories for select
  to authenticated
  using (
    (select private.is_admin())
    or exists (
      select 1 from public.games g
      where g.id = game_id and g.user_id = (select auth.uid())
    )
  );

create policy "game_questions: read own, admin reads all"
  on public.game_questions for select
  to authenticated
  using (
    (select private.is_admin())
    or exists (
      select 1 from public.games g
      where g.id = game_id and g.user_id = (select auth.uid())
    )
  );

create policy "history: read own"
  on public.user_question_history for select
  to authenticated
  using (user_id = (select auth.uid()));

revoke insert, update, delete on
  public.games, public.game_categories, public.game_questions, public.user_question_history
  from anon, authenticated;

-- -----------------------------------------------------------------------------
-- packages
-- -----------------------------------------------------------------------------
create policy "packages: read active, admin reads all"
  on public.packages for select
  to anon, authenticated
  using (is_active or (select private.is_admin()));

create policy "packages: admin writes"
  on public.packages for all
  to authenticated
  using ((select private.is_admin()))
  with check ((select private.is_admin()));

-- -----------------------------------------------------------------------------
-- purchases / ledger: read own, admin reads all, writes via RPC only
-- -----------------------------------------------------------------------------
create policy "purchases: read own, admin reads all"
  on public.purchases for select
  to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()));

create policy "ledger: read own, admin reads all"
  on public.balance_ledger for select
  to authenticated
  using (user_id = (select auth.uid()) or (select private.is_admin()));

revoke insert, update, delete on public.purchases, public.balance_ledger from anon, authenticated;

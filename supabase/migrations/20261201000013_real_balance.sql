-- =============================================================================
-- 0013 get_balance returns the real paid balance (decided 2026-12-01, provisional).
--
-- A refund removes all the games of the refunded purchase, even ones already
-- played, so the balance can go below zero (e.g. -1). Before this, get_balance
-- showed 0 in that case, and a player who then bought 1 game still saw 0.
-- Now the app sees -1 and can say "you owe 1 game from a refund; your next
-- purchase covers it". start_game already needs a balance of at least 1.
-- Open with the client: keep this, or refund only the unplayed games.
-- =============================================================================

create or replace function public.get_balance()
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_uid uuid := private.require_user();
begin
  return jsonb_build_object(
    -- Can be negative after a refund of games that were already played.
    'paid_games', private.balance_of(v_uid),
    'free_games', greatest(
                    (private.setting('free_games_per_account'))::integer
                    - private.free_claims_count(v_uid), 0)
  );
end;
$$;

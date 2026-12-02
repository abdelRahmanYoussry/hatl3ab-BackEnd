-- =============================================================================
-- 0014 One product id per package on both stores (decided 2026-12-01):
--   hatl3ab_games_1 / hatl3ab_games_2 / hatl3ab_games_3  (consumable products)
-- The sample packages used 'hatl3ab.games.N' on iOS; align them. No-op where
-- those ids do not exist (e.g. a fresh production project).
-- =============================================================================

update public.packages
set ios_product_id = replace(ios_product_id, 'hatl3ab.games.', 'hatl3ab_games_')
where ios_product_id like 'hatl3ab.games.%';

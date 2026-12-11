-- =============================================================================
-- 0021 The question timer turns red after a minute (client decision,
-- 2026-12-11). It replaces the open "10 seconds for the other team" idea.
--   * The timer still counts up from 00:00 and never closes the question.
--   * After `question_warn_seconds` the app shows the timer in red; the host
--     still judges.
-- =============================================================================

insert into public.app_settings (key, value, description) values
  ('question_warn_seconds', '60',
   'The question timer turns red after this many seconds. It never closes the question.')
on conflict (key) do update set value = excluded.value, description = excluded.description;

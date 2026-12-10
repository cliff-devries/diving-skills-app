-- =============================================
-- DIVING SKILLS — Migration v97: DivePractice template flag
-- Fixes "Sync failed ... could not find the 'is_template' column".
-- Safe to re-run. Adds a column only; no data is changed.
-- =============================================

-- Left nullable on purpose: a multi-row upsert sends NULL for any row
-- that lacks the key, which NOT NULL would reject.
ALTER TABLE public.dive_practice_plans
  ADD COLUMN IF NOT EXISTS is_template BOOLEAN DEFAULT false;

NOTIFY pgrst, 'reload schema';

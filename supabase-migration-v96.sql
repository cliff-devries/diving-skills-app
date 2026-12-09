-- ============================================================
-- v96 — Dive Sign-Up activity types
-- Adds su_activities.kind: 'practice' | 'competition' | 'event'.
-- Existing activities become 'event'. Safe to re-run.
-- Run this BEFORE the matching dive-signup.html / su-api.js deploy.
-- ============================================================

ALTER TABLE public.su_activities
  ADD COLUMN IF NOT EXISTS kind TEXT NOT NULL DEFAULT 'event';

ALTER TABLE public.su_activities DROP CONSTRAINT IF EXISTS su_activities_kind_check;
ALTER TABLE public.su_activities
  ADD CONSTRAINT su_activities_kind_check CHECK (kind IN ('practice', 'competition', 'event'));

NOTIFY pgrst, 'reload schema';

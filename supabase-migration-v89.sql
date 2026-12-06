-- =============================================================
-- Migration v89 — DiveAttendance: practice rating on attendance
-- Adds att_records.practice ('good' | 'bad' | '') for the roll
-- screen's "Good practice / Bad practice" option. Medical uses the
-- existing status column (new code 'M'). Safe to re-run.
-- =============================================================

ALTER TABLE public.att_records
  ADD COLUMN IF NOT EXISTS practice TEXT NOT NULL DEFAULT '';

NOTIFY pgrst, 'reload schema';

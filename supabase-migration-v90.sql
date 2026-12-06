-- DiveAttendance: Late / Medical / Excused become markers on top of Present/Absent.
-- status is now 'P', 'A' or ''. flags holds any of 'late', 'medical', 'excused'.
-- Medical/Excused absences don't count against the attendance rate (handled in the app).
-- Safe to run more than once.

ALTER TABLE public.att_records ADD COLUMN IF NOT EXISTS flags TEXT[] NOT NULL DEFAULT '{}';

UPDATE public.att_records SET status='P',
  flags=CASE WHEN 'late'=ANY(flags) THEN flags ELSE array_append(flags,'late') END, updated_at=now()
WHERE status='L';

UPDATE public.att_records SET status='A',
  flags=CASE WHEN 'medical'=ANY(flags) THEN flags ELSE array_append(flags,'medical') END, updated_at=now()
WHERE status='M';

UPDATE public.att_records SET status='A',
  flags=CASE WHEN 'excused'=ANY(flags) THEN flags ELSE array_append(flags,'excused') END, updated_at=now()
WHERE status='E';

NOTIFY pgrst, 'reload schema';

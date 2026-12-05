-- =============================================================
-- Migration v88 — DiveAttendance: idempotent repair of v87
-- Safe to run whether v87 ran fully, partly, or not at all.
-- Creates any missing att_* tables/indexes, (re)creates the
-- coach-only RLS policies, grants API access, and reloads the
-- PostgREST schema cache so the tables are visible immediately.
-- =============================================================

CREATE TABLE IF NOT EXISTS public.att_groups (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  color       TEXT NOT NULL DEFAULT '#43A047',
  schedule    TEXT NOT NULL DEFAULT '',
  archived    BOOLEAN NOT NULL DEFAULT false,
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.att_divers (
  id          TEXT PRIMARY KEY,
  name        TEXT NOT NULL,
  group_ids   TEXT[] NOT NULL DEFAULT '{}',
  active      BOOLEAN NOT NULL DEFAULT true,
  ext_id      TEXT,
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.att_records (
  id          TEXT PRIMARY KEY,
  date        TEXT NOT NULL,
  group_id    TEXT NOT NULL,
  diver_id    TEXT NOT NULL,
  status      TEXT NOT NULL DEFAULT '',
  note        TEXT NOT NULL DEFAULT '',
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS public.att_sessions (
  id          TEXT PRIMARY KEY,   -- format: "YYYY-MM-DD|group_id"
  date        TEXT NOT NULL,
  group_id    TEXT NOT NULL,
  note        TEXT NOT NULL DEFAULT '',
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['att_groups','att_divers','att_records','att_sessions'] LOOP
    EXECUTE format('ALTER TABLE public.%I ENABLE ROW LEVEL SECURITY', t);

    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_select', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_insert', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_update', t);
    EXECUTE format('DROP POLICY IF EXISTS %I ON public.%I', t || '_delete', t);

    EXECUTE format('CREATE POLICY %I ON public.%I FOR SELECT TO authenticated USING (public.crm_is_coach())', t || '_select', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR INSERT TO authenticated WITH CHECK (public.crm_is_coach())', t || '_insert', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR UPDATE TO authenticated USING (public.crm_is_coach()) WITH CHECK (public.crm_is_coach())', t || '_update', t);
    EXECUTE format('CREATE POLICY %I ON public.%I FOR DELETE TO authenticated USING (public.crm_is_coach())', t || '_delete', t);

    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON public.%I TO authenticated', t);
    EXECUTE format('REVOKE ALL ON public.%I FROM anon', t);
  END LOOP;
END $$;

CREATE INDEX IF NOT EXISTS att_records_date_group ON public.att_records (date, group_id);
CREATE INDEX IF NOT EXISTS att_records_diver      ON public.att_records (diver_id);
CREATE INDEX IF NOT EXISTS att_records_updated    ON public.att_records (updated_at);
CREATE INDEX IF NOT EXISTS att_groups_updated     ON public.att_groups  (updated_at);
CREATE INDEX IF NOT EXISTS att_divers_updated     ON public.att_divers  (updated_at);
CREATE INDEX IF NOT EXISTS att_sessions_updated   ON public.att_sessions (updated_at);

NOTIFY pgrst, 'reload schema';

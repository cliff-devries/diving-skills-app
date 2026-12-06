-- =============================================================
-- Migration v91 — DiveAttendance: multi-coach / multi-device sync
--  1. att_groups gets start_time, duration, days, info so every
--     coach's phone sees the same class details.
--  2. updated_at is now stamped by the DATABASE when a change
--     arrives (so each phone's "what's new since I last checked"
--     can't miss late uploads or be thrown off by a wrong clock).
--  3. client_updated_at keeps WHEN the edit was made. An older
--     edit that arrives late (phone was offline) never overwrites
--     a newer one.
-- Old cached copies of the app keep working. Safe to run twice.
-- =============================================================

ALTER TABLE public.att_groups ADD COLUMN IF NOT EXISTS start_time TEXT;
ALTER TABLE public.att_groups ADD COLUMN IF NOT EXISTS duration   INTEGER;
ALTER TABLE public.att_groups ADD COLUMN IF NOT EXISTS days       INTEGER[];
ALTER TABLE public.att_groups ADD COLUMN IF NOT EXISTS info       TEXT;

ALTER TABLE public.att_groups   ADD COLUMN IF NOT EXISTS client_updated_at TIMESTAMPTZ;
ALTER TABLE public.att_divers   ADD COLUMN IF NOT EXISTS client_updated_at TIMESTAMPTZ;
ALTER TABLE public.att_records  ADD COLUMN IF NOT EXISTS client_updated_at TIMESTAMPTZ;
ALTER TABLE public.att_sessions ADD COLUMN IF NOT EXISTS client_updated_at TIMESTAMPTZ;

UPDATE public.att_groups   SET client_updated_at = updated_at WHERE client_updated_at IS NULL;
UPDATE public.att_divers   SET client_updated_at = updated_at WHERE client_updated_at IS NULL;
UPDATE public.att_records  SET client_updated_at = updated_at WHERE client_updated_at IS NULL;
UPDATE public.att_sessions SET client_updated_at = updated_at WHERE client_updated_at IS NULL;

CREATE OR REPLACE FUNCTION public.att_stamp() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE same_data BOOLEAN;
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.client_updated_at := COALESCE(NEW.client_updated_at, now());
  ELSE
    -- stale edit from a phone that was offline: ignore it
    IF NEW.client_updated_at < OLD.client_updated_at THEN RETURN NULL; END IF;
    same_data := (to_jsonb(NEW) - 'updated_at' - 'client_updated_at')
               = (to_jsonb(OLD) - 'updated_at' - 'client_updated_at');
    IF NEW.client_updated_at IS NOT DISTINCT FROM OLD.client_updated_at THEN
      -- identical re-upload: nothing to do. Different data with no newer
      -- edit time (an older cached copy of the app): accept it as "now".
      IF same_data THEN RETURN NULL; END IF;
      NEW.client_updated_at := now();
    END IF;
  END IF;
  NEW.updated_at := now();
  RETURN NEW;
END $$;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['att_groups','att_divers','att_records','att_sessions'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON public.%I', t || '_stamp', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE ON public.%I FOR EACH ROW EXECUTE FUNCTION public.att_stamp()', t || '_stamp', t);
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';

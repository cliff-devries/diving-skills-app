-- Migration v95 — the CRM stage drives DiveDrills and Attendance
--
--   Member  -> the diver is a real DiveDrills diver (roster row) AND an active Attendance student
--   Dropped -> (from Member/Graduated) the diver becomes inactive in DiveDrills and Attendance
--   Back to Member -> everything is restored
-- Removing/restoring a diver in DiveManager (status inactive/active) moves the CRM stage the same way.
-- Graduated is left alone (still in DiveDrills and Attendance). Past data is never deleted.
-- New Attendance students start with no class; a coach assigns the class in Attendance.
-- Adds diver_counts() and crm_reconcile_members() (preview first) for Data Check.
-- Safe to re-run.

-- ---- Attendance row for a diver ----
CREATE OR REPLACE FUNCTION public.att_sync_diver(p_diver UUID, p_on BOOLEAN)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE nm TEXT;
BEGIN
  IF p_on THEN
    SELECT btrim(coalesce(first_name,'') || ' ' || coalesce(last_name,'')) INTO nm FROM public.profiles WHERE id = p_diver;
    IF EXISTS (SELECT 1 FROM public.att_divers WHERE ext_id = p_diver::TEXT) THEN
      UPDATE public.att_divers SET active = TRUE, name = COALESCE(NULLIF(nm,''), name), updated_at = now(), client_updated_at = now()
       WHERE ext_id = p_diver::TEXT AND (active IS DISTINCT FROM TRUE OR name IS DISTINCT FROM COALESCE(NULLIF(nm,''), name));
    ELSE
      INSERT INTO public.att_divers (id, name, group_ids, active, ext_id, client_updated_at)
      VALUES (substr(replace(gen_random_uuid()::TEXT, '-', ''), 1, 12), COALESCE(NULLIF(nm,''), 'Diver'), '{}', TRUE, p_diver::TEXT, now());
    END IF;
  ELSE
    UPDATE public.att_divers SET active = FALSE, updated_at = now(), client_updated_at = now()
     WHERE ext_id = p_diver::TEXT AND active IS DISTINCT FROM FALSE;
  END IF;
END $$;

-- ---- put a real diver in / out of DiveDrills + Attendance (idempotent) ----
CREATE OR REPLACE FUNCTION public.crm_apply_diver_state(p_diver UUID, p_in BOOLEAN)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  p public.profiles%ROWTYPE;
  v_coach UUID;
BEGIN
  SELECT * INTO p FROM public.profiles WHERE id = p_diver;
  IF NOT FOUND OR p.role <> 'diver' OR p.status = 'prospect' THEN RETURN; END IF;

  IF p_in THEN
    IF p.status = 'inactive' THEN
      UPDATE public.profiles SET status = CASE WHEN auth_user_id IS NOT NULL THEN 'active' ELSE 'unclaimed' END WHERE id = p_diver;
    END IF;
    IF p.status <> 'rejected' THEN
      IF NOT EXISTS (SELECT 1 FROM public.roster WHERE diver_id = p_diver) THEN
        SELECT c.id INTO v_coach FROM public.profiles c
         WHERE c.id = COALESCE((SELECT assigned_coach_id FROM public.crm_leads WHERE converted_diver_id = p_diver LIMIT 1), p.created_by_coach_id)
           AND c.role IN ('coach','super_user') AND c.status = 'active';
        IF v_coach IS NULL THEN
          SELECT c.id INTO v_coach FROM public.profiles c
           WHERE c.id = public.crm_current_coach_id() AND c.role IN ('coach','super_user') AND c.status = 'active';
        END IF;
        IF v_coach IS NULL THEN
          SELECT c.id INTO v_coach FROM public.profiles c
           WHERE c.is_super_user AND c.role IN ('coach','super_user') AND c.status = 'active' ORDER BY c.created_at LIMIT 1;
        END IF;
        IF v_coach IS NOT NULL THEN
          INSERT INTO public.roster (coach_id, diver_id) VALUES (v_coach, p_diver) ON CONFLICT DO NOTHING;
        END IF;
      END IF;
      PERFORM public.att_sync_diver(p_diver, TRUE);
    END IF;
  ELSE
    IF p.status NOT IN ('inactive','rejected') THEN
      UPDATE public.profiles SET status = 'inactive' WHERE id = p_diver;
    END IF;
    DELETE FROM public.roster WHERE diver_id = p_diver;
    PERFORM public.att_sync_diver(p_diver, FALSE);
  END IF;
END $$;

-- ---- CRM stage -> diver state ----
CREATE OR REPLACE FUNCTION public.crm_leads_stage_to_diver()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.converted_diver_id IS NULL THEN RETURN NULL; END IF;
  IF NEW.stage = 'member' THEN
    PERFORM public.crm_apply_diver_state(NEW.converted_diver_id, TRUE);
  ELSIF NEW.stage = 'dropped' AND OLD.stage IN ('member','graduated') THEN
    PERFORM public.crm_apply_diver_state(NEW.converted_diver_id, FALSE);
  END IF;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS crm_leads_stage_to_diver ON public.crm_leads;
CREATE TRIGGER crm_leads_stage_to_diver
  AFTER UPDATE OF stage ON public.crm_leads
  FOR EACH ROW WHEN (OLD.stage IS DISTINCT FROM NEW.stage)
  EXECUTE FUNCTION public.crm_leads_stage_to_diver();

-- ---- DiveManager removing / restoring a diver -> CRM stage + Attendance ----
CREATE OR REPLACE FUNCTION public.profiles_status_to_crm()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'inactive' AND OLD.status <> 'prospect' THEN
    PERFORM public.att_sync_diver(NEW.id, FALSE);
    UPDATE public.crm_leads SET stage = 'dropped'
     WHERE converted_diver_id = NEW.id AND stage IN ('member','graduated');
  ELSIF OLD.status = 'inactive' AND NEW.status IN ('active','unclaimed','pending') THEN
    PERFORM public.att_sync_diver(NEW.id, TRUE);
    UPDATE public.crm_leads SET stage = 'member'
     WHERE converted_diver_id = NEW.id AND stage = 'dropped';
  END IF;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS profiles_status_to_crm ON public.profiles;
CREATE TRIGGER profiles_status_to_crm
  AFTER UPDATE OF status ON public.profiles
  FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status AND NEW.role = 'diver')
  EXECUTE FUNCTION public.profiles_status_to_crm();

-- ---- the three numbers that should agree ----
CREATE OR REPLACE FUNCTION public.diver_counts()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public AS $$
BEGIN
  IF NOT public.crm_is_coach() THEN RAISE EXCEPTION 'Coaches only'; END IF;
  RETURN jsonb_build_object(
    'crm_members',     (SELECT count(*) FROM public.crm_leads l JOIN public.profiles p ON p.id = l.converted_diver_id
                         WHERE l.stage = 'member' AND p.status <> 'prospect'),
    'crm_graduated',   (SELECT count(*) FROM public.crm_leads l JOIN public.profiles p ON p.id = l.converted_diver_id
                         WHERE l.stage = 'graduated' AND p.status NOT IN ('prospect','inactive','rejected')),
    'divedrills',      (SELECT count(*) FROM public.profiles WHERE role = 'diver' AND status NOT IN ('prospect','inactive','rejected')),
    'attendance',      (SELECT count(*) FROM public.att_divers a JOIN public.profiles p ON p.id::TEXT = a.ext_id
                         WHERE a.active AND p.role = 'diver' AND p.status NOT IN ('prospect','inactive','rejected')),
    'attendance_unlinked', (SELECT count(*) FROM public.att_divers a
                         WHERE a.active AND NOT EXISTS (SELECT 1 FROM public.profiles p WHERE p.id::TEXT = a.ext_id AND p.role = 'diver'
                                                          AND p.status NOT IN ('prospect','inactive','rejected')))
  );
END $$;

-- ---- bring existing data in line with the CRM stages (preview first) ----
CREATE OR REPLACE FUNCTION public.crm_reconcile_members(p_dry_run BOOLEAN DEFAULT TRUE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  r RECORD;
  v_in INT := 0; v_out INT := 0;
  v_in_names JSONB := '[]'::jsonb; v_out_names JSONB := '[]'::jsonb;
  v_result JSONB;
BEGIN
  IF NOT public.crm_is_super() THEN RAISE EXCEPTION 'Only a super user can do this'; END IF;

  FOR r IN
    SELECT l.id AS lead_id, l.stage, p.id AS pid, p.status, btrim(coalesce(p.first_name,'') || ' ' || coalesce(p.last_name,'')) AS nm,
           EXISTS (SELECT 1 FROM public.roster ro WHERE ro.diver_id = p.id) AS on_roster,
           EXISTS (SELECT 1 FROM public.att_divers a WHERE a.ext_id = p.id::TEXT AND a.active) AS in_att
      FROM public.crm_leads l JOIN public.profiles p ON p.id = l.converted_diver_id
     WHERE p.role = 'diver' AND p.status <> 'prospect' AND l.stage IN ('member','dropped')
  LOOP
    IF r.stage = 'member' AND r.status <> 'rejected' AND (r.status = 'inactive' OR NOT r.on_roster OR NOT r.in_att) THEN
      v_in := v_in + 1;
      IF jsonb_array_length(v_in_names) < 8 THEN v_in_names := v_in_names || to_jsonb(r.nm); END IF;
      IF NOT p_dry_run THEN PERFORM public.crm_apply_diver_state(r.pid, TRUE); END IF;
    ELSIF r.stage = 'dropped' AND (r.status NOT IN ('inactive','rejected') OR r.on_roster OR r.in_att) THEN
      v_out := v_out + 1;
      IF jsonb_array_length(v_out_names) < 8 THEN v_out_names := v_out_names || to_jsonb(r.nm); END IF;
      IF NOT p_dry_run THEN PERFORM public.crm_apply_diver_state(r.pid, FALSE); END IF;
    END IF;
  END LOOP;

  v_result := jsonb_build_object('add', v_in, 'remove', v_out, 'add_sample', v_in_names, 'remove_sample', v_out_names, 'dry_run', p_dry_run);
  RETURN v_result;
END $$;

REVOKE ALL ON FUNCTION public.att_sync_diver(UUID, BOOLEAN)        FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.crm_apply_diver_state(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.diver_counts()                       FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_reconcile_members(BOOLEAN)       FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.diver_counts()                  TO authenticated;
GRANT EXECUTE ON FUNCTION public.crm_reconcile_members(BOOLEAN)  TO authenticated;

NOTIFY pgrst, 'reload schema';

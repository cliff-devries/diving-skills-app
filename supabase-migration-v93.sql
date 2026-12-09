-- =====================================================================
-- v93: the CRM is the one place a diver's identity is edited
-- =====================================================================
--  1. Edits to a CRM lead (diver name, birthdate, gender) or its parent
--     contact (name, email, phone) are written straight to the linked
--     DiveDrills diver profile, so every app shows the same data. The
--     change log (v92) records each one.
--  2. crm_adopt_divers(dry_run): super user only. Creates a CRM record
--     (contact + Member lead, linked) for every active DiveDrills diver
--     that has none, copying name, birthdate, gender and parent details
--     once. Siblings with the same parent email share one contact.
--  3. crm_push_to_diver(lead) / crm_push_all_to_divers(): copy the CRM
--     values onto the profile now (fixes divers whose names drifted).
-- Run after v92. Safe to re-run.
-- =====================================================================

-- ---- helper: parent display name from a contact ----
CREATE OR REPLACE FUNCTION public.crm_parent_name(c public.crm_contacts)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT NULLIF(btrim(COALESCE(c.full_name,'') || ' ' || COALESCE(c.last_name,'')), '')
$$;

-- ---- core: copy one lead's identity onto its diver profile ----
CREATE OR REPLACE FUNCTION public.crm_sync_diver_from_lead(p_lead UUID, p_fill_only BOOLEAN DEFAULT FALSE)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  l public.crm_leads%ROWTYPE;
  c public.crm_contacts%ROWTYPE;
BEGIN
  SELECT * INTO l FROM public.crm_leads WHERE id = p_lead;
  IF NOT FOUND OR l.converted_diver_id IS NULL THEN RETURN; END IF;
  IF l.contact_id IS NOT NULL THEN
    SELECT * INTO c FROM public.crm_contacts WHERE id = l.contact_id;
  END IF;

  UPDATE public.profiles p SET
    first_name    = l.first_name,
    last_name     = COALESCE(l.last_name, p.last_name),
    date_of_birth = CASE WHEN p_fill_only THEN COALESCE(l.date_of_birth, p.date_of_birth) ELSE l.date_of_birth END,
    gender        = CASE WHEN p_fill_only THEN COALESCE(l.gender, p.gender) ELSE l.gender END,
    parent_guardian_name = CASE WHEN c.id IS NULL THEN p.parent_guardian_name
                                WHEN p_fill_only THEN COALESCE(public.crm_parent_name(c), p.parent_guardian_name)
                                ELSE public.crm_parent_name(c) END,
    parent_email  = CASE WHEN c.id IS NULL THEN p.parent_email
                         WHEN p_fill_only THEN COALESCE(c.email, p.parent_email) ELSE c.email END,
    parent_phone  = CASE WHEN c.id IS NULL THEN p.parent_phone
                         WHEN p_fill_only THEN COALESCE(c.phone, p.parent_phone) ELSE c.phone END
  WHERE p.id = l.converted_diver_id AND p.role = 'diver';
END;
$$;
REVOKE ALL ON FUNCTION public.crm_sync_diver_from_lead(UUID, BOOLEAN) FROM PUBLIC, anon, authenticated;

-- ---- triggers: CRM edit -> profile ----
CREATE OR REPLACE FUNCTION public.crm_lead_push_to_diver()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.converted_diver_id IS NULL THEN RETURN NEW; END IF;
  PERFORM public.crm_sync_diver_from_lead(
    NEW.id, OLD.converted_diver_id IS DISTINCT FROM NEW.converted_diver_id);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS crm_lead_push_to_diver ON public.crm_leads;
CREATE TRIGGER crm_lead_push_to_diver
  AFTER UPDATE OF first_name, last_name, date_of_birth, gender, converted_diver_id, contact_id ON public.crm_leads
  FOR EACH ROW EXECUTE FUNCTION public.crm_lead_push_to_diver();

CREATE OR REPLACE FUNCTION public.crm_contact_push_to_divers()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT id FROM public.crm_leads WHERE contact_id = NEW.id AND converted_diver_id IS NOT NULL LOOP
    PERFORM public.crm_sync_diver_from_lead(r.id, FALSE);
  END LOOP;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS crm_contact_push_to_divers ON public.crm_contacts;
CREATE TRIGGER crm_contact_push_to_divers
  AFTER UPDATE OF full_name, last_name, email, phone ON public.crm_contacts
  FOR EACH ROW EXECUTE FUNCTION public.crm_contact_push_to_divers();

-- ---- manual push (one lead / all) ----
CREATE OR REPLACE FUNCTION public.crm_push_to_diver(p_lead UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF public.crm_current_coach_id() IS NULL THEN RAISE EXCEPTION 'Only active coaches can do this'; END IF;
  PERFORM public.crm_sync_diver_from_lead(p_lead, FALSE);
END;
$$;

CREATE OR REPLACE FUNCTION public.crm_push_all_to_divers()
RETURNS INTEGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE r RECORD; n INTEGER := 0;
BEGIN
  IF NOT public.crm_is_super() THEN RAISE EXCEPTION 'Only a super user can do this'; END IF;
  FOR r IN SELECT id FROM public.crm_leads WHERE converted_diver_id IS NOT NULL LOOP
    PERFORM public.crm_sync_diver_from_lead(r.id, FALSE); n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

-- ---- create CRM records for divers that have none ----
CREATE OR REPLACE FUNCTION public.crm_adopt_divers(p_dry_run BOOLEAN DEFAULT TRUE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  p public.profiles%ROWTYPE;
  v_coach UUID := public.crm_current_coach_id();
  v_email TEXT; v_pname TEXT; v_pfirst TEXT; v_plast TEXT; v_contact UUID;
  v_created INT := 0; v_new_contacts INT := 0; v_reused INT := 0; v_skipped INT := 0;
  v_names JSONB := '[]'::jsonb;
  v_result JSONB;
BEGIN
  IF NOT public.crm_is_super() THEN RAISE EXCEPTION 'Only a super user can do this'; END IF;

  FOR p IN
    SELECT * FROM public.profiles pr
     WHERE pr.role = 'diver' AND pr.status NOT IN ('inactive','rejected')
       AND NOT EXISTS (SELECT 1 FROM public.crm_leads l WHERE l.converted_diver_id = pr.id)
     ORDER BY pr.last_name, pr.first_name
  LOOP
    IF btrim(COALESCE(p.first_name,'')) = '' THEN v_skipped := v_skipped + 1; CONTINUE; END IF;

    v_contact := NULL;
    v_email := NULLIF(lower(btrim(COALESCE(p.parent_email,''))), '');
    v_pname := NULLIF(btrim(COALESCE(p.parent_guardian_name,'')), '');
    IF v_pname IS NOT NULL AND position(' ' IN v_pname) > 0 THEN
      v_pfirst := regexp_replace(v_pname, '\s+\S+$', '');
      v_plast  := substring(v_pname FROM '\S+$');
    ELSE
      v_pfirst := COALESCE(v_pname, ''); v_plast := NULL;
    END IF;

    IF v_email IS NOT NULL THEN
      SELECT id INTO v_contact FROM public.crm_contacts WHERE lower(email) = v_email;
      IF v_contact IS NOT NULL THEN v_reused := v_reused + 1; END IF;
    END IF;
    IF v_contact IS NULL AND (v_email IS NOT NULL OR v_pname IS NOT NULL OR NULLIF(btrim(COALESCE(p.parent_phone,'')),'') IS NOT NULL) THEN
      INSERT INTO public.crm_contacts (full_name, last_name, email, phone, relationship, created_by)
      VALUES (v_pfirst, v_plast, v_email, NULLIF(btrim(COALESCE(p.parent_phone,'')),''), 'Parent/Guardian', v_coach)
      RETURNING id INTO v_contact;
      v_new_contacts := v_new_contacts + 1;
    END IF;

    INSERT INTO public.crm_leads (contact_id, first_name, last_name, date_of_birth, gender, stage, source,
                                  converted_diver_id, converted_at, created_by)
    VALUES (v_contact, btrim(p.first_name), NULLIF(btrim(COALESCE(p.last_name,'')),''), p.date_of_birth,
            CASE WHEN p.gender IN ('Male','Female','Other') THEN p.gender END,
            'member', 'DiveDrills', p.id, NOW(), v_coach);
    v_created := v_created + 1;
    IF jsonb_array_length(v_names) < 8 THEN
      v_names := v_names || to_jsonb(btrim(p.first_name || ' ' || COALESCE(p.last_name,'')));
    END IF;
  END LOOP;

  v_result := jsonb_build_object('divers', v_created, 'new_contacts', v_new_contacts,
      'shared_contacts', v_reused, 'skipped_no_name', v_skipped, 'sample', v_names, 'dry_run', p_dry_run);
  IF p_dry_run THEN
    RAISE EXCEPTION '%', v_result::TEXT USING ERRCODE = 'DR001';
  END IF;
  RETURN v_result;
EXCEPTION WHEN SQLSTATE 'DR001' THEN
  RETURN SQLERRM::jsonb;
END;
$$;

REVOKE ALL ON FUNCTION public.crm_push_to_diver(UUID)      FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_push_all_to_divers()     FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_adopt_divers(BOOLEAN)    FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.crm_push_to_diver(UUID)   TO authenticated;
GRANT EXECUTE ON FUNCTION public.crm_push_all_to_divers()  TO authenticated;
GRANT EXECUTE ON FUNCTION public.crm_adopt_divers(BOOLEAN) TO authenticated;

NOTIFY pgrst, 'reload schema';

-- ---- Coaches can still change club fields (level, group, coach, start date, nickname) of a
-- diver that has a CRM record, but name, birthdate and parent contact stay as the CRM has them.
CREATE OR REPLACE FUNCTION public.update_diver_profile_by_coach(
  p_diver_id            UUID,
  p_first_name          TEXT,
  p_last_name           TEXT,
  p_nickname            TEXT,
  p_date_of_birth       DATE,
  p_current_level       INTEGER,
  p_diver_group         TEXT,
  p_assigned_coach_name TEXT,
  p_start_date          DATE,
  p_parent_email        TEXT,
  p_parent_phone        TEXT,
  p_aqua_group          TEXT
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE v_crm BOOLEAN;
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.profiles
    WHERE auth_user_id = auth.uid()
      AND role IN ('coach', 'super_user')
      AND status = 'active'
  ) THEN
    RAISE EXCEPTION 'Not authorized';
  END IF;

  v_crm := EXISTS (SELECT 1 FROM public.crm_leads WHERE converted_diver_id = p_diver_id);

  UPDATE public.profiles SET
    first_name          = CASE WHEN v_crm THEN first_name ELSE NULLIF(TRIM(COALESCE(p_first_name, '')), '') END,
    last_name           = CASE WHEN v_crm THEN last_name  ELSE NULLIF(TRIM(COALESCE(p_last_name, '')), '') END,
    full_name           = CASE WHEN v_crm THEN full_name
                               ELSE TRIM(CONCAT_WS(' ', NULLIF(TRIM(COALESCE(p_first_name,'')), ''), NULLIF(TRIM(COALESCE(p_last_name,'')), ''))) END,
    nickname            = NULLIF(TRIM(COALESCE(p_nickname, '')), ''),
    date_of_birth       = CASE WHEN v_crm THEN date_of_birth ELSE p_date_of_birth END,
    current_level       = p_current_level,
    diver_group         = p_diver_group,
    assigned_coach_name = p_assigned_coach_name,
    start_date          = p_start_date,
    parent_email        = CASE WHEN v_crm THEN parent_email ELSE p_parent_email END,
    parent_phone        = CASE WHEN v_crm THEN parent_phone ELSE p_parent_phone END,
    aqua_group          = CASE WHEN v_crm THEN COALESCE(
                                   (SELECT EXTRACT(YEAR FROM now())::int - EXTRACT(YEAR FROM date_of_birth)::int FROM public.profiles WHERE id = p_diver_id AND date_of_birth IS NOT NULL)::text,
                                   p_aqua_group, 'TBD')
                               ELSE COALESCE(p_aqua_group, 'TBD') END
  WHERE id = p_diver_id
    AND role = 'diver';
END;
$$;
GRANT EXECUTE ON FUNCTION public.update_diver_profile_by_coach TO authenticated;
NOTIFY pgrst, 'reload schema';

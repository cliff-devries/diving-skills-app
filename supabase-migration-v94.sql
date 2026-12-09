-- Migration v94 — one diver record from the first sign-up (status change, not a copy)
--
-- A diver now has exactly one profiles row from the moment the sign-up form (or Add Lead)
-- gives the CRM a diver name. That row has status 'prospect': no roster row, no login,
-- hidden from every DiveDrills / DiveManager / Attendance list. crm_leads.converted_diver_id
-- points at it from the start and the v93 write-through keeps it current. "Convert to Diver"
-- just flips the status prospect -> unclaimed and adds the roster row; nothing is copied.
-- Safe to re-run.

ALTER TABLE public.profiles DROP CONSTRAINT IF EXISTS profiles_status_check;
ALTER TABLE public.profiles ADD CONSTRAINT profiles_status_check
  CHECK (status = ANY (ARRAY['unclaimed'::text,'pending'::text,'active'::text,'inactive'::text,'rejected'::text,'prospect'::text]));

-- ---- who can read prospects: coaches only (the broad lookup policy now skips them) ----
DROP POLICY IF EXISTS "profiles: authenticated lookup by email" ON public.profiles;
CREATE POLICY "profiles: authenticated lookup by email"
  ON public.profiles FOR SELECT
  USING (auth.role() = 'authenticated' AND role = 'diver' AND status <> 'prospect');

DROP POLICY IF EXISTS "profiles: coach reads prospects" ON public.profiles;
CREATE POLICY "profiles: coach reads prospects"
  ON public.profiles FOR SELECT
  USING (status = 'prospect' AND public.crm_is_coach());

-- ---- prospect profiles stay out of the diver change log (the flip to a real diver is logged) ----
CREATE OR REPLACE FUNCTION public.log_diver_change()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  cols  TEXT[] := ARRAY['first_name','last_name','nickname','date_of_birth','gender','email','phone',
                        'parent_guardian_name','parent_email','parent_phone','current_level','diver_group',
                        'assigned_coach_name','start_date','aqua_group','status','notes','diver_class_ids',
                        'merged_into','role'];
  col   TEXT;
  o     JSONB;
  n     JSONB := to_jsonb(NEW);
  chg   JSONB := '{}'::jsonb;
  actor UUID;
  actor_name TEXT;
BEGIN
  IF NEW.status = 'prospect' THEN RETURN NULL; END IF;

  IF NEW.role IS DISTINCT FROM 'diver' AND (TG_OP = 'INSERT' OR OLD.role IS DISTINCT FROM 'diver') THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    FOREACH col IN ARRAY cols LOOP
      IF n -> col IS NOT NULL AND n -> col <> 'null'::jsonb THEN
        chg := chg || jsonb_build_object(col, jsonb_build_object('new', n -> col));
      END IF;
    END LOOP;
  ELSE
    o := to_jsonb(OLD);
    FOREACH col IN ARRAY cols LOOP
      IF (o -> col) IS DISTINCT FROM (n -> col) THEN
        chg := chg || jsonb_build_object(col, jsonb_build_object('old', o -> col, 'new', n -> col));
      END IF;
    END LOOP;
  END IF;

  IF chg = '{}'::jsonb THEN RETURN NULL; END IF;

  SELECT id, full_name INTO actor, actor_name FROM public.profiles WHERE auth_user_id = auth.uid() LIMIT 1;

  INSERT INTO public.diver_change_log (diver_id, diver_name, action, changed_by, changed_by_name, changes)
  VALUES (NEW.id,
          btrim(coalesce(NEW.first_name, '') || ' ' || coalesce(NEW.last_name, '')),
          CASE WHEN TG_OP = 'INSERT' THEN 'create' ELSE 'update' END,
          actor, actor_name, chg);
  RETURN NULL;
END $$;

-- ---- Data Check audit ignores prospects ----
CREATE OR REPLACE FUNCTION public.diver_audit()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER STABLE SET search_path = public AS $$
DECLARE
  out JSONB;
BEGIN
  IF NOT public.crm_is_coach() THEN RAISE EXCEPTION 'Coaches only'; END IF;

  WITH live AS (
    SELECT p.*,
           lower(regexp_replace(btrim(coalesce(NULLIF(btrim(coalesce(p.first_name,'') || ' ' || coalesce(p.last_name,'')), ''), p.full_name, '')), '\s+', ' ', 'g')) AS nm,
           btrim(regexp_replace(btrim(coalesce(p.first_name,'') || ' ' || coalesce(p.last_name,'')), '\s+', ' ', 'g')) AS display
      FROM public.profiles p
     WHERE p.role = 'diver' AND p.status NOT IN ('inactive', 'rejected', 'prospect')
  ),
  dups AS (
    SELECT nm, jsonb_agg(jsonb_build_object(
             'id', id, 'first_name', first_name, 'last_name', last_name, 'date_of_birth', date_of_birth,
             'status', status, 'parent_email', parent_email, 'has_login', auth_user_id IS NOT NULL,
             'created_at', created_at,
             'roster_rows', (SELECT count(*) FROM public.roster r WHERE r.diver_id = live.id),
             'skills_done', (SELECT count(*) FROM public.skill_completions s WHERE s.diver_id = live.id),
             'attendance_links', (SELECT count(*) FROM public.att_divers a WHERE a.ext_id = live.id::TEXT)
           ) ORDER BY created_at) AS members
      FROM live GROUP BY nm HAVING count(*) > 1
  )
  SELECT jsonb_build_object(
    'generated_at', now(),
    'diver_count', (SELECT count(*) FROM live),
    'duplicates', coalesce((SELECT jsonb_agg(jsonb_build_object('name', nm, 'members', members) ORDER BY nm) FROM dups), '[]'::jsonb),
    'att_unlinked', coalesce((
      SELECT jsonb_agg(jsonb_build_object(
               'att_id', a.id, 'att_name', a.name,
               'suggestions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', l.id, 'name', l.display)) FROM live l
                                         WHERE l.nm = lower(regexp_replace(btrim(a.name), '\s+', ' ', 'g'))), '[]'::jsonb))
               ORDER BY a.name)
        FROM public.att_divers a
       WHERE a.active AND (a.ext_id IS NULL OR NOT EXISTS (SELECT 1 FROM live l WHERE l.id::TEXT = a.ext_id))), '[]'::jsonb),
    'att_name_differs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('att_id', a.id, 'att_name', a.name, 'profile_id', l.id, 'profile_name', l.display) ORDER BY l.display)
        FROM public.att_divers a JOIN live l ON l.id::TEXT = a.ext_id
       WHERE a.active AND btrim(regexp_replace(a.name, '\s+', ' ', 'g')) <> l.display), '[]'::jsonb),
    'crm_name_differs', coalesce((
      SELECT jsonb_agg(jsonb_build_object('lead_id', c.id, 'crm_name', btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')),
                                          'profile_id', l.id, 'profile_name', btrim(regexp_replace(btrim(coalesce(l.first_name,'') || ' ' || coalesce(l.last_name,'')), '\s+', ' ', 'g'))) ORDER BY c.first_name)
        FROM public.crm_leads c JOIN public.profiles l ON l.id = c.converted_diver_id
       WHERE l.role = 'diver'
         AND btrim(regexp_replace(btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')), '\s+', ' ', 'g'))
          <> btrim(regexp_replace(btrim(coalesce(l.first_name,'') || ' ' || coalesce(l.last_name,'')), '\s+', ' ', 'g'))), '[]'::jsonb),
    'crm_members_unlinked', coalesce((
      SELECT jsonb_agg(jsonb_build_object('lead_id', c.id, 'crm_name', btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')),
                                          'suggestions', coalesce((SELECT jsonb_agg(jsonb_build_object('id', l.id, 'name', l.display)) FROM live l
                                            WHERE l.nm = lower(regexp_replace(btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,'')), '\s+', ' ', 'g'))), '[]'::jsonb))
             ORDER BY c.first_name)
        FROM public.crm_leads c WHERE c.stage = 'member' AND c.converted_diver_id IS NULL), '[]'::jsonb)
  ) INTO out;
  RETURN out;
END $$;

-- ---- create the one diver record when a lead has a diver name ----
CREATE OR REPLACE FUNCTION public.crm_leads_ensure_diver()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id UUID;
BEGIN
  IF NEW.converted_diver_id IS NOT NULL OR btrim(COALESCE(NEW.first_name, '')) = '' THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.profiles (first_name, last_name, role, status, current_level)
  VALUES (btrim(NEW.first_name), NULLIF(btrim(COALESCE(NEW.last_name, '')), ''), 'diver', 'prospect', 0)
  RETURNING id INTO v_id;
  UPDATE public.crm_leads SET converted_diver_id = v_id WHERE id = NEW.id;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS crm_leads_ensure_diver ON public.crm_leads;
CREATE TRIGGER crm_leads_ensure_diver
  AFTER INSERT OR UPDATE OF first_name ON public.crm_leads
  FOR EACH ROW EXECUTE FUNCTION public.crm_leads_ensure_diver();

-- ---- deleting a lead removes its prospect record (a real diver is never deleted) ----
CREATE OR REPLACE FUNCTION public.crm_leads_drop_prospect()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.converted_diver_id IS NOT NULL THEN
    DELETE FROM public.profiles WHERE id = OLD.converted_diver_id AND status = 'prospect';
  END IF;
  RETURN NULL;
END $$;

DROP TRIGGER IF EXISTS crm_leads_drop_prospect ON public.crm_leads;
CREATE TRIGGER crm_leads_drop_prospect
  AFTER DELETE ON public.crm_leads
  FOR EACH ROW EXECUTE FUNCTION public.crm_leads_drop_prospect();

-- ---- Member still needs a real diver, not a prospect ----
CREATE OR REPLACE FUNCTION public.crm_leads_stage_guard()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.stage = 'member' AND (
       NEW.converted_diver_id IS NULL
       OR EXISTS (SELECT 1 FROM public.profiles WHERE id = NEW.converted_diver_id AND status = 'prospect')) THEN
    RAISE EXCEPTION 'A lead can only become a Member by being converted to a diver';
  END IF;
  RETURN NEW;
END $$;

-- ---- Convert to Diver: flip the existing record (create one only for a nameless-turned-named edge case) ----
CREATE OR REPLACE FUNCTION public.crm_convert_lead_to_diver(
  p_lead_id           UUID,
  p_current_level     INTEGER DEFAULT 0,
  p_assigned_coach_id UUID DEFAULT NULL
)
RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_coach_id     UUID := public.crm_current_coach_id();
  v_lead         public.crm_leads%ROWTYPE;
  v_roster_coach UUID;
  v_coach_name   TEXT;
  v_status       TEXT;
BEGIN
  IF v_coach_id IS NULL THEN RAISE EXCEPTION 'Only active coaches can do this'; END IF;
  IF p_current_level IS NOT NULL AND (p_current_level < 0 OR p_current_level > 12) THEN
    RAISE EXCEPTION 'Level must be between 0 and 12';
  END IF;

  SELECT * INTO v_lead FROM public.crm_leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lead not found'; END IF;
  IF btrim(COALESCE(v_lead.first_name, '')) = '' THEN
    RAISE EXCEPTION 'Add the diver''s first name before converting';
  END IF;

  IF v_lead.converted_diver_id IS NOT NULL THEN
    SELECT status INTO v_status FROM public.profiles WHERE id = v_lead.converted_diver_id;
    IF v_status IS DISTINCT FROM 'prospect' THEN
      RAISE EXCEPTION 'This lead has already been converted to a diver';
    END IF;
  ELSE
    PERFORM public.crm_leads_ensure_diver_for(p_lead_id);
    SELECT * INTO v_lead FROM public.crm_leads WHERE id = p_lead_id;
  END IF;

  v_roster_coach := COALESCE(p_assigned_coach_id, v_lead.assigned_coach_id, v_coach_id);
  SELECT full_name INTO v_coach_name FROM public.profiles
   WHERE id = v_roster_coach AND role IN ('coach', 'super_user') AND status = 'active';
  IF v_coach_name IS NULL THEN RAISE EXCEPTION 'Selected coach is not valid'; END IF;

  PERFORM public.crm_sync_diver_from_lead(p_lead_id, FALSE);

  UPDATE public.profiles
     SET status = 'unclaimed', current_level = p_current_level, created_by_coach_id = v_coach_id,
         assigned_coach_name = v_coach_name, start_date = CURRENT_DATE
   WHERE id = v_lead.converted_diver_id AND status = 'prospect';

  INSERT INTO public.roster (coach_id, diver_id) VALUES (v_roster_coach, v_lead.converted_diver_id)
  ON CONFLICT DO NOTHING;

  UPDATE public.crm_leads
     SET converted_at = NOW(), assigned_coach_id = v_roster_coach, stage = 'member'
   WHERE id = p_lead_id;

  INSERT INTO public.crm_activities (lead_id, kind, body, created_by)
  VALUES (p_lead_id, 'other', 'Converted to a DivePractice diver (same record, status changed from prospect)', v_coach_id);

  RETURN v_lead.converted_diver_id;
END $$;

-- helper used above when a lead somehow has a name but no record yet
CREATE OR REPLACE FUNCTION public.crm_leads_ensure_diver_for(p_lead UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE l public.crm_leads%ROWTYPE; v_id UUID;
BEGIN
  SELECT * INTO l FROM public.crm_leads WHERE id = p_lead;
  IF NOT FOUND OR l.converted_diver_id IS NOT NULL OR btrim(COALESCE(l.first_name, '')) = '' THEN RETURN; END IF;
  INSERT INTO public.profiles (first_name, last_name, role, status, current_level)
  VALUES (btrim(l.first_name), NULLIF(btrim(COALESCE(l.last_name, '')), ''), 'diver', 'prospect', 0)
  RETURNING id INTO v_id;
  UPDATE public.crm_leads SET converted_diver_id = v_id WHERE id = p_lead;
END $$;

-- ---- Link to an existing DivePractice diver: the sign-up's prospect record is dropped, never merged by hand ----
CREATE OR REPLACE FUNCTION public.crm_link_lead_to_existing_diver(p_lead_id UUID, p_diver_id UUID)
RETURNS UUID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_coach_id UUID := public.crm_current_coach_id();
  v_lead     public.crm_leads%ROWTYPE;
  v_old      UUID;
  v_old_stat TEXT;
BEGIN
  IF v_coach_id IS NULL THEN RAISE EXCEPTION 'Only active coaches can do this'; END IF;

  SELECT * INTO v_lead FROM public.crm_leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'Lead not found'; END IF;

  v_old := v_lead.converted_diver_id;
  IF v_old IS NOT NULL THEN
    SELECT status INTO v_old_stat FROM public.profiles WHERE id = v_old;
    IF v_old_stat IS DISTINCT FROM 'prospect' THEN
      RAISE EXCEPTION 'This lead is already linked to a diver';
    END IF;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_diver_id AND role = 'diver' AND status <> 'prospect') THEN
    RAISE EXCEPTION 'That diver profile was not found';
  END IF;
  IF EXISTS (SELECT 1 FROM public.crm_leads WHERE converted_diver_id = p_diver_id AND id <> p_lead_id) THEN
    RAISE EXCEPTION 'That diver is already linked to another contact';
  END IF;

  UPDATE public.crm_leads
     SET converted_diver_id = p_diver_id, converted_at = NOW(), stage = 'member'
   WHERE id = p_lead_id;

  IF v_old IS NOT NULL AND v_old <> p_diver_id THEN
    DELETE FROM public.profiles WHERE id = v_old AND status = 'prospect';
  END IF;

  INSERT INTO public.crm_activities (lead_id, kind, body, created_by)
  VALUES (p_lead_id, 'other', 'Linked to an existing DivePractice diver profile (no new profile created)', v_coach_id);

  RETURN p_diver_id;
END $$;

REVOKE ALL ON FUNCTION public.crm_convert_lead_to_diver(UUID, INTEGER, UUID) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_link_lead_to_existing_diver(UUID, UUID)    FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.crm_leads_ensure_diver_for(UUID)               FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.crm_convert_lead_to_diver(UUID, INTEGER, UUID) TO authenticated;
GRANT EXECUTE ON FUNCTION public.crm_link_lead_to_existing_diver(UUID, UUID)    TO authenticated;

-- ---- backfill: every named lead without a record gets its prospect record now ----
UPDATE public.crm_leads SET first_name = first_name
 WHERE converted_diver_id IS NULL AND btrim(COALESCE(first_name, '')) <> '';

NOTIFY pgrst, 'reload schema';

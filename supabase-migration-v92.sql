-- =============================================================
-- Migration v92 — One record per diver: change log, merge, data check
--
--  1. diver_change_log   Every change to a diver profile is recorded
--                        (who, when, old value, new value). Coaches can
--                        read it; nobody can edit or delete it.
--  2. merge_diver_profiles(keep, drop, dry_run)
--                        Super users only. Moves everything attached to
--                        the duplicate (roster, parent links, skills,
--                        attendance link, CRM link ...) onto the profile
--                        being kept, then deactivates the duplicate
--                        (never deletes it). dry_run=true only previews.
--  3. diver_audit()      Coaches. Read-only report: duplicate profiles,
--                        Attendance divers not linked / with a different
--                        name, CRM leads with a different name.
--  4. link_att_diver / att_use_profile_name
--                        Coaches. Link an Attendance diver to a profile and
--                        copy the profile's name onto it.
--
-- Changes no existing data. Safe to run more than once.
-- =============================================================

ALTER TABLE public.profiles
  ADD COLUMN IF NOT EXISTS merged_into UUID REFERENCES public.profiles(id) ON DELETE SET NULL;

-- ---------- 1. change log ----------

CREATE TABLE IF NOT EXISTS public.diver_change_log (
  id               BIGSERIAL PRIMARY KEY,
  at               TIMESTAMPTZ NOT NULL DEFAULT now(),
  diver_id         UUID NOT NULL,
  diver_name       TEXT,
  action           TEXT NOT NULL,
  changed_by       UUID,
  changed_by_name  TEXT,
  changes          JSONB NOT NULL DEFAULT '{}'::jsonb
);
CREATE INDEX IF NOT EXISTS idx_diver_change_log_diver ON public.diver_change_log (diver_id, at DESC);
CREATE INDEX IF NOT EXISTS idx_diver_change_log_at    ON public.diver_change_log (at DESC);

ALTER TABLE public.diver_change_log ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "diver_change_log: coaches read" ON public.diver_change_log;
CREATE POLICY "diver_change_log: coaches read" ON public.diver_change_log
  FOR SELECT TO authenticated USING (public.crm_is_coach());
REVOKE ALL ON public.diver_change_log FROM anon, authenticated;
GRANT SELECT ON public.diver_change_log TO authenticated;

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

DROP TRIGGER IF EXISTS trg_log_diver_change ON public.profiles;
CREATE TRIGGER trg_log_diver_change
  AFTER INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.log_diver_change();

-- ---------- 2. merge two profiles ----------

CREATE OR REPLACE FUNCTION public.merge_diver_profiles(p_keep UUID, p_drop UUID, p_dry_run BOOLEAN DEFAULT FALSE)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  k        public.profiles%ROWTYPE;
  d        public.profiles%ROWTYPE;
  fk       RECORD;
  tids     TID[];
  t        TID;
  moved    JSONB := '{}'::jsonb;
  removed  JSONB := '{}'::jsonb;
  n_moved  INT;
  n_gone   INT;
  key      TEXT;
  safe_to_drop_duplicates TEXT[] := ARRAY['roster','parent_diver','skill_completions','level_completions','skill_ratings'];
  att_n    INT;
  actor    UUID;
  actor_name TEXT;
  result   JSONB;
  msg      TEXT;
BEGIN
  IF NOT public.crm_is_super() THEN
    RAISE EXCEPTION 'Only a super user can merge divers';
  END IF;
  IF p_keep IS NULL OR p_drop IS NULL OR p_keep = p_drop THEN
    RAISE EXCEPTION 'Choose two different divers';
  END IF;

  SELECT * INTO k FROM public.profiles WHERE id = p_keep FOR UPDATE;
  SELECT * INTO d FROM public.profiles WHERE id = p_drop FOR UPDATE;
  IF k.id IS NULL OR d.id IS NULL THEN RAISE EXCEPTION 'Diver not found'; END IF;
  IF k.role <> 'diver' OR d.role <> 'diver' THEN RAISE EXCEPTION 'Only diver profiles can be merged'; END IF;
  IF d.status = 'inactive' AND d.merged_into IS NOT NULL THEN RAISE EXCEPTION 'That profile was already merged'; END IF;
  IF k.auth_user_id IS NOT NULL AND d.auth_user_id IS NOT NULL THEN
    RAISE EXCEPTION 'Both profiles have their own login. Ask one family to stop using theirs first.';
  END IF;

  -- Move every reference to the duplicate onto the kept profile.
  FOR fk IN
    SELECT c.conrelid::regclass::TEXT AS tbl, a.attname::TEXT AS col, c.conrelid::regclass::TEXT AS short
      FROM pg_constraint c
      JOIN pg_attribute a ON a.attrelid = c.conrelid AND a.attnum = c.conkey[1]
     WHERE c.contype = 'f'
       AND c.confrelid = 'public.profiles'::regclass
       AND array_length(c.conkey, 1) = 1
     ORDER BY 1, 2
  LOOP
    EXECUTE format('SELECT array_agg(ctid) FROM %s WHERE %I = $1', fk.tbl, fk.col) INTO tids USING p_drop;
    CONTINUE WHEN tids IS NULL;
    n_moved := 0; n_gone := 0;
    FOREACH t IN ARRAY tids LOOP
      BEGIN
        EXECUTE format('UPDATE %s SET %I = $1 WHERE ctid = $2', fk.tbl, fk.col) USING p_keep, t;
        n_moved := n_moved + 1;
      EXCEPTION WHEN unique_violation THEN
        IF replace(fk.tbl, 'public.', '') = ANY (safe_to_drop_duplicates) THEN
          EXECUTE format('DELETE FROM %s WHERE ctid = $1', fk.tbl) USING t;
          n_gone := n_gone + 1;
        ELSE
          RAISE EXCEPTION 'Both profiles already have a record in % (%). Resolve that one by hand first.',
            replace(fk.tbl, 'public.', ''), fk.col;
        END IF;
      END;
    END LOOP;
    key := replace(fk.tbl, 'public.', '') || '.' || fk.col;
    IF n_moved > 0 THEN moved   := moved   || jsonb_build_object(key, n_moved); END IF;
    IF n_gone  > 0 THEN removed := removed || jsonb_build_object(key, n_gone);  END IF;
  END LOOP;

  -- DiveAttendance link (text id, no foreign key)
  UPDATE public.att_divers SET ext_id = p_keep::TEXT WHERE ext_id = p_drop::TEXT;
  GET DIAGNOSTICS att_n = ROW_COUNT;
  IF att_n > 0 THEN moved := moved || jsonb_build_object('att_divers.ext_id', att_n); END IF;

  -- Move the login (a family account) if only the duplicate has one.
  IF d.auth_user_id IS NOT NULL AND k.auth_user_id IS NULL THEN
    UPDATE public.profiles SET auth_user_id = NULL WHERE id = p_drop;
    UPDATE public.profiles SET auth_user_id = d.auth_user_id WHERE id = p_keep;
  END IF;

  -- Fill blanks on the kept profile from the duplicate (never overwrite).
  UPDATE public.profiles SET
    nickname             = COALESCE(NULLIF(btrim(k.nickname), ''), d.nickname),
    date_of_birth        = COALESCE(k.date_of_birth, d.date_of_birth),
    gender               = COALESCE(k.gender, d.gender),
    phone                = COALESCE(NULLIF(btrim(k.phone), ''), d.phone),
    parent_guardian_name = COALESCE(NULLIF(btrim(k.parent_guardian_name), ''), d.parent_guardian_name),
    parent_email         = COALESCE(NULLIF(btrim(k.parent_email), ''), d.parent_email),
    parent_phone         = COALESCE(NULLIF(btrim(k.parent_phone), ''), d.parent_phone),
    current_level        = COALESCE(k.current_level, d.current_level),
    diver_group          = COALESCE(NULLIF(btrim(k.diver_group), ''), d.diver_group),
    assigned_coach_name  = COALESCE(NULLIF(btrim(k.assigned_coach_name), ''), d.assigned_coach_name),
    start_date           = COALESCE(k.start_date, d.start_date),
    avatar_url           = COALESCE(k.avatar_url, d.avatar_url),
    notes                = COALESCE(NULLIF(btrim(k.notes), ''), d.notes),
    diver_class_ids      = ARRAY(SELECT DISTINCT x FROM unnest(coalesce(k.diver_class_ids, '{}') || coalesce(d.diver_class_ids, '{}')) x)
  WHERE id = p_keep;

  -- Deactivate (never delete) the duplicate and remember where it went.
  UPDATE public.profiles
     SET status = 'inactive', merged_into = p_keep, invite_token = NULL, invite_token_expires_at = NULL
   WHERE id = p_drop;

  result := jsonb_build_object('keep', p_keep, 'drop', p_drop, 'moved', moved, 'duplicates_removed', removed, 'dry_run', p_dry_run);

  IF NOT p_dry_run THEN
    SELECT id, full_name INTO actor, actor_name FROM public.profiles WHERE auth_user_id = auth.uid() LIMIT 1;
    INSERT INTO public.diver_change_log (diver_id, diver_name, action, changed_by, changed_by_name, changes)
    VALUES (p_keep, btrim(coalesce(k.first_name, '') || ' ' || coalesce(k.last_name, '')), 'merge', actor, actor_name,
            jsonb_build_object('merged_from', jsonb_build_object('id', p_drop, 'name', btrim(coalesce(d.first_name, '') || ' ' || coalesce(d.last_name, ''))),
                               'moved', moved, 'duplicates_removed', removed));
    RETURN result;
  END IF;

  -- preview: undo everything, hand the result back
  RAISE EXCEPTION '%', result::TEXT USING ERRCODE = 'DR001';
EXCEPTION WHEN SQLSTATE 'DR001' THEN
  GET STACKED DIAGNOSTICS msg = MESSAGE_TEXT;
  RETURN msg::JSONB;
END $$;

-- ---------- 3. data check (read-only) ----------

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
     WHERE p.role = 'diver' AND p.status NOT IN ('inactive', 'rejected')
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

-- ---------- 4. Attendance link helpers ----------

CREATE OR REPLACE FUNCTION public.link_att_diver(p_att TEXT, p_profile UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.crm_is_coach() THEN RAISE EXCEPTION 'Coaches only'; END IF;
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE id = p_profile AND role = 'diver') THEN
    RAISE EXCEPTION 'Diver profile not found';
  END IF;
  UPDATE public.att_divers SET ext_id = p_profile::TEXT WHERE id = p_att;
END $$;

CREATE OR REPLACE FUNCTION public.att_use_profile_name(p_att TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE nm TEXT;
BEGIN
  IF NOT public.crm_is_coach() THEN RAISE EXCEPTION 'Coaches only'; END IF;
  SELECT btrim(coalesce(p.first_name,'') || ' ' || coalesce(p.last_name,'')) INTO nm
    FROM public.att_divers a JOIN public.profiles p ON p.id::TEXT = a.ext_id WHERE a.id = p_att;
  IF nm IS NULL OR nm = '' THEN RAISE EXCEPTION 'That Attendance diver is not linked to a profile'; END IF;
  UPDATE public.att_divers SET name = nm WHERE id = p_att;
END $$;

REVOKE ALL ON FUNCTION public.merge_diver_profiles(UUID, UUID, BOOLEAN) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.diver_audit()                              FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.link_att_diver(TEXT, UUID)                 FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.att_use_profile_name(TEXT)                 FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.merge_diver_profiles(UUID, UUID, BOOLEAN) TO authenticated;
GRANT EXECUTE ON FUNCTION public.diver_audit()                              TO authenticated;
GRANT EXECUTE ON FUNCTION public.link_att_diver(TEXT, UUID)                 TO authenticated;
GRANT EXECUTE ON FUNCTION public.att_use_profile_name(TEXT)                 TO authenticated;

NOTIFY pgrst, 'reload schema';

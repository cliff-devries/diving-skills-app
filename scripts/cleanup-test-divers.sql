-- One-off cleanup of test divers (Dec 9, 2026). NOT a migration; run by hand in the
-- Supabase SQL editor.
--
-- STEP 1: run PART 1 alone (select everything from "PART 1" down to the line before
--         "PART 2"). It only reads. Look at the will_delete column.
-- STEP 2: if the list is right, run PART 2. It deletes in one transaction: if anything
--         goes wrong, nothing is deleted. Each deleted diver is written to the change log.
--
-- Rule: a DiveDrills diver or CRM lead is deleted only if its first name is in the list
-- below AND it has no last name. Anyone with the same first name AND a last name is
-- listed as KEEP so a real "Jenny Smith" is never touched. Divers with a login are KEEP.

-- ================= PART 1: PREVIEW (read only) =================
WITH names(n) AS (VALUES ('cord'),('dash'),('fin'),('for'),('jenny'),('jimmy'),('joey'),('rin'),('spin'),('tin'),('tyn'))
SELECT 'DiveDrills diver' AS kind, p.id::text AS id,
       btrim(coalesce(p.first_name,'') || ' ' || coalesce(p.last_name,'')) AS name, p.status,
       (SELECT count(*) FROM roster r WHERE r.diver_id = p.id) AS roster_rows,
       (SELECT count(*) FROM skill_completions s WHERE s.diver_id = p.id) AS skills_done,
       (SELECT count(*) FROM att_records a JOIN att_divers d ON d.id = a.diver_id WHERE d.ext_id = p.id::text) AS attendance_marks,
       CASE WHEN btrim(coalesce(p.last_name,'')) = '' AND p.auth_user_id IS NULL THEN 'DELETE'
            WHEN p.auth_user_id IS NOT NULL THEN 'KEEP (has a login)'
            ELSE 'KEEP (has a last name)' END AS will_delete
  FROM profiles p
 WHERE p.role = 'diver' AND lower(btrim(p.first_name)) IN (SELECT n FROM names)
UNION ALL
SELECT 'Attendance diver', d.id, d.name, CASE WHEN d.active THEN 'active' ELSE 'inactive' END,
       0, 0, (SELECT count(*) FROM att_records a WHERE a.diver_id = d.id),
       CASE WHEN lower(btrim(d.name)) IN (SELECT n FROM names) THEN 'DELETE'
            ELSE 'KEEP (name has more than a first name)' END
  FROM att_divers d
 WHERE lower(split_part(btrim(d.name), ' ', 1)) IN (SELECT n FROM names)
UNION ALL
SELECT 'CRM lead', l.id::text, btrim(coalesce(l.first_name,'') || ' ' || coalesce(l.last_name,'')), l.stage::text,
       0, 0, 0,
       CASE WHEN btrim(coalesce(l.last_name,'')) = '' THEN 'DELETE' ELSE 'KEEP (has a last name)' END
  FROM crm_leads l
 WHERE lower(btrim(l.first_name)) IN (SELECT n FROM names)
ORDER BY 1, 3;

-- ================= PART 2: DELETE (run only after checking Part 1) =================
DO $$
DECLARE
  v_ids UUID[];
  v_att TEXT[];
  v_leads UUID[];
  r RECORD;
BEGIN
  SELECT coalesce(array_agg(p.id), '{}') INTO v_ids FROM profiles p
   WHERE p.role = 'diver' AND p.auth_user_id IS NULL AND btrim(coalesce(p.last_name,'')) = ''
     AND lower(btrim(p.first_name)) IN ('cord','dash','fin','for','jenny','jimmy','joey','rin','spin','tin','tyn');

  SELECT coalesce(array_agg(d.id), '{}') INTO v_att FROM att_divers d
   WHERE lower(btrim(d.name)) IN ('cord','dash','fin','for','jenny','jimmy','joey','rin','spin','tin','tyn')
      OR d.ext_id = ANY (SELECT x::text FROM unnest(v_ids) x);

  SELECT coalesce(array_agg(l.id), '{}') INTO v_leads FROM crm_leads l
   WHERE btrim(coalesce(l.last_name,'')) = ''
     AND lower(btrim(l.first_name)) IN ('cord','dash','fin','for','jenny','jimmy','joey','rin','spin','tin','tyn');

  FOR r IN SELECT id, btrim(coalesce(first_name,'') || ' ' || coalesce(last_name,'')) AS nm FROM profiles WHERE id = ANY (v_ids) LOOP
    INSERT INTO diver_change_log (diver_id, diver_name, action, changes)
    VALUES (r.id, r.nm, 'delete', jsonb_build_object('reason', 'test diver cleanup'));
  END LOOP;

  DELETE FROM att_records WHERE diver_id = ANY (v_att);
  DELETE FROM att_divers  WHERE id = ANY (v_att);
  DELETE FROM roster                WHERE diver_id = ANY (v_ids);
  DELETE FROM parent_diver          WHERE diver_id = ANY (v_ids);
  DELETE FROM skill_completions     WHERE diver_id = ANY (v_ids);
  DELETE FROM skill_test_attempts   WHERE diver_id = ANY (v_ids);
  DELETE FROM level_completions     WHERE diver_id = ANY (v_ids);
  DELETE FROM skill_ratings         WHERE diver_id = ANY (v_ids);
  DELETE FROM crm_leads WHERE id = ANY (v_leads);
  DELETE FROM profiles  WHERE id = ANY (v_ids);

  RAISE NOTICE 'Deleted % DiveDrills divers, % Attendance divers, % CRM leads', cardinality(v_ids), cardinality(v_att), cardinality(v_leads);
END $$;

-- Optional, after Part 2: CRM contacts that no longer have any lead. Preview first:
--   SELECT id, full_name, last_name, email FROM crm_contacts c
--    WHERE NOT EXISTS (SELECT 1 FROM crm_leads l WHERE l.contact_id = c.id);
-- then delete exactly those rows by id if they are test contacts.
NOTIFY pgrst, 'reload schema';

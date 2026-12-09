-- One-off cleanup (Dec 9, 2026): remove coaches and parents from the Attendance diver list.
-- NOT a migration; run by hand in the Supabase SQL editor.
-- STEP 1: run PART 1 alone (read only). STEP 2: run PART 2 (one transaction, all or nothing).
--
-- Rule: delete an Attendance diver when it is linked to a profile that is not a diver, OR it
-- is unlinked, has the same name as a coach/parent profile, and no DiveDrills diver has that
-- name. Attendance marks for those entries are deleted with them.

-- ================= PART 1: PREVIEW (read only) =================
WITH nm AS (
  SELECT lower(btrim(coalesce(first_name,'') || ' ' || coalesce(last_name,''))) AS n, role FROM profiles
), hit AS (
  SELECT d.id, d.name, d.active, p.role AS linked_role,
         CASE WHEN p.id IS NOT NULL AND p.role <> 'diver' THEN 'linked to ' || p.role || ' profile'
              WHEN p.id IS NULL AND d.ext_id IS NULL
               AND EXISTS (SELECT 1 FROM nm WHERE nm.role <> 'diver' AND nm.n = lower(btrim(d.name)))
               AND NOT EXISTS (SELECT 1 FROM nm WHERE nm.role = 'diver' AND nm.n = lower(btrim(d.name)))
                   THEN 'typed in, same name as a non-diver profile'
         END AS why
    FROM att_divers d LEFT JOIN profiles p ON p.id::text = d.ext_id
)
SELECT h.id, h.name, h.active, h.why,
       (SELECT count(*) FROM att_records a WHERE a.diver_id = h.id) AS attendance_marks
  FROM hit h WHERE h.why IS NOT NULL ORDER BY h.name;

-- ================= PART 2: DELETE =================
DO $$
DECLARE v_att TEXT[];
BEGIN
  SELECT coalesce(array_agg(h.id), '{}') INTO v_att FROM (
    SELECT d.id,
           CASE WHEN p.id IS NOT NULL AND p.role <> 'diver' THEN true
                WHEN p.id IS NULL AND d.ext_id IS NULL
                 AND EXISTS (SELECT 1 FROM profiles c WHERE c.role <> 'diver'
                       AND lower(btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,''))) = lower(btrim(d.name)))
                 AND NOT EXISTS (SELECT 1 FROM profiles c WHERE c.role = 'diver'
                       AND lower(btrim(coalesce(c.first_name,'') || ' ' || coalesce(c.last_name,''))) = lower(btrim(d.name)))
                     THEN true ELSE false END AS hit
      FROM att_divers d LEFT JOIN profiles p ON p.id::text = d.ext_id
  ) h WHERE h.hit;

  DELETE FROM att_records WHERE diver_id = ANY (v_att);
  DELETE FROM att_divers  WHERE id = ANY (v_att);
  RAISE NOTICE 'Deleted % Attendance entries', cardinality(v_att);
END $$;
NOTIFY pgrst, 'reload schema';

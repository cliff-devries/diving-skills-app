-- =============================================
-- DIVING SKILLS — Migration v98: dashboard "Divers on Roster" = CRM members
-- Safe to re-run. Adds one read-only function; no data is changed.
-- =============================================

-- Divers and parents see the dashboard card too but cannot read CRM tables,
-- so this returns only the number. Same rule as diver_counts() crm_members.
CREATE OR REPLACE FUNCTION public.club_member_count()
RETURNS INT LANGUAGE sql SECURITY DEFINER STABLE SET search_path = public AS $$
  SELECT count(*)::INT
    FROM public.crm_leads l
    JOIN public.profiles p ON p.id = l.converted_diver_id
   WHERE l.stage = 'member' AND p.status <> 'prospect';
$$;

REVOKE ALL ON FUNCTION public.club_member_count() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.club_member_count() TO authenticated;

NOTIFY pgrst, 'reload schema';

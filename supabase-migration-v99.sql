-- Migration v99: diver profile photos (coach-only)
--
-- Photos live in a PRIVATE Storage bucket, "diver-photos", one square JPEG per
-- diver at "<profile id>.jpg". Only active coaches / super users can read or
-- write the files (crm_is_coach()). profiles.photo_path / photo_updated_at say
-- which divers have a photo; the apps read the file through short-lived signed
-- URLs, so a leaked link stops working.
--
-- If the INSERT INTO storage.buckets below fails with a permissions error,
-- create the bucket by hand in the Supabase dashboard (Storage -> New bucket:
-- name "diver-photos", Public OFF, file size limit 1 MB, allowed types
-- image/jpeg, image/png, image/webp) and run the rest of this file again.

ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS photo_path       TEXT;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS photo_updated_at TIMESTAMPTZ;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('diver-photos', 'diver-photos', FALSE, 1048576, ARRAY['image/jpeg', 'image/png', 'image/webp'])
ON CONFLICT (id) DO UPDATE
  SET public = FALSE,
      file_size_limit = 1048576,
      allowed_mime_types = ARRAY['image/jpeg', 'image/png', 'image/webp'];

DROP POLICY IF EXISTS "diver-photos: coach read"   ON storage.objects;
DROP POLICY IF EXISTS "diver-photos: coach add"    ON storage.objects;
DROP POLICY IF EXISTS "diver-photos: coach change" ON storage.objects;
DROP POLICY IF EXISTS "diver-photos: coach remove" ON storage.objects;

CREATE POLICY "diver-photos: coach read" ON storage.objects
  FOR SELECT TO authenticated
  USING (bucket_id = 'diver-photos' AND public.crm_is_coach());

CREATE POLICY "diver-photos: coach add" ON storage.objects
  FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'diver-photos' AND public.crm_is_coach());

CREATE POLICY "diver-photos: coach change" ON storage.objects
  FOR UPDATE TO authenticated
  USING (bucket_id = 'diver-photos' AND public.crm_is_coach())
  WITH CHECK (bucket_id = 'diver-photos' AND public.crm_is_coach());

CREATE POLICY "diver-photos: coach remove" ON storage.objects
  FOR DELETE TO authenticated
  USING (bucket_id = 'diver-photos' AND public.crm_is_coach());

-- Records (or clears, when p_path is NULL) a diver's photo. Coaches only. Works
-- for prospects too, so a photo taken at a trial is kept when they join.
CREATE OR REPLACE FUNCTION public.set_diver_photo(p_profile UUID, p_path TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT public.crm_is_coach() THEN
    RAISE EXCEPTION 'Only coaches can change diver photos';
  END IF;
  UPDATE public.profiles
     SET photo_path       = p_path,
         photo_updated_at = CASE WHEN p_path IS NULL THEN NULL ELSE NOW() END
   WHERE id = p_profile AND role = 'diver';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Diver not found';
  END IF;
END $$;

REVOKE ALL ON FUNCTION public.set_diver_photo(UUID, TEXT) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.set_diver_photo(UUID, TEXT) TO authenticated;

NOTIFY pgrst, 'reload schema';

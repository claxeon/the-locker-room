-- P-001: close privilege escalation, review-integrity and RPC abuse holes
-- Project: tlr (bnyowpthjooswdgqolhm)

-- 1. profiles: non-admins cannot change privileged columns ------------------
CREATE OR REPLACE FUNCTION public.guard_profile_update()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
BEGIN
  -- Only API roles are restricted; SQL editor, service_role and SECURITY DEFINER code pass.
  IF current_user NOT IN ('anon', 'authenticated') OR public.is_current_user_admin() THEN
    RETURN NEW;
  END IF;
  IF NEW.id IS DISTINCT FROM OLD.id
     OR NEW.email IS DISTINCT FROM OLD.email
     OR NEW.is_admin IS DISTINCT FROM OLD.is_admin
     OR NEW.verification_status IS DISTINCT FROM OLD.verification_status
     OR NEW.verification_notes IS DISTINCT FROM OLD.verification_notes
     OR NEW.secondary_affiliations IS DISTINCT FROM OLD.secondary_affiliations
     OR NEW.created_at IS DISTINCT FROM OLD.created_at THEN
    RAISE EXCEPTION 'Not allowed to change protected profile fields' USING ERRCODE = '42501';
  END IF;
  -- Changing affiliation after approval sends the profile back to verification.
  IF OLD.verification_status = 'approved'
     AND (NEW.school_id IS DISTINCT FROM OLD.school_id OR NEW.sport IS DISTINCT FROM OLD.sport) THEN
    NEW.verification_status := 'pending';
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS guard_profile_update ON public.profiles;
CREATE TRIGGER guard_profile_update BEFORE UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.guard_profile_update();

-- handle_new_user (SECURITY DEFINER trigger) creates profiles; clients never insert.
DROP POLICY IF EXISTS "profiles: service role insert" ON public.profiles;

-- 2. reviews: insert must match the reviewer's verified affiliation ----------
CREATE OR REPLACE FUNCTION public.normalize_sport(s text)
RETURNS text LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT lower(trim(regexp_replace(coalesce(s, ''), '\s+(Men''s|Women''s|Mixed|Coed)\s*$', '', 'i')))
$$;

DROP POLICY IF EXISTS "reviews: verified insert" ON public.reviews;
CREATE POLICY "reviews: verified insert" ON public.reviews
  FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND moderation_status = 'pending'
    AND helpful_count = 0
    AND flagged_count = 0
    AND moderation_notes IS NULL
    AND EXISTS (
      SELECT 1 FROM public.profiles p
      WHERE p.id = auth.uid()
        AND p.verification_status = 'approved'
        AND (
          (p.school_id = reviews.school_id
           AND public.normalize_sport(p.sport) = public.normalize_sport(reviews.sport))
          OR EXISTS (
            SELECT 1 FROM jsonb_array_elements(p.secondary_affiliations) aff
            WHERE coalesce((aff ->> 'verified')::boolean, false)
              AND (aff ->> 'school_id')::integer = reviews.school_id
              AND public.normalize_sport(aff ->> 'sport') = public.normalize_sport(reviews.sport)
          )
        )
    )
  );

-- Authors may edit text/ratings of their pending review, not counters or moderation.
CREATE OR REPLACE FUNCTION public.guard_review_update()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $$
BEGIN
  -- Counter RPCs are SECURITY DEFINER, so they run as the owner and pass here.
  IF current_user NOT IN ('anon', 'authenticated') OR public.is_current_user_admin() THEN
    RETURN NEW;
  END IF;
  IF NEW.user_id IS DISTINCT FROM OLD.user_id
     OR NEW.school_id IS DISTINCT FROM OLD.school_id
     OR NEW.moderation_status IS DISTINCT FROM OLD.moderation_status
     OR NEW.moderation_notes IS DISTINCT FROM OLD.moderation_notes
     OR NEW.helpful_count IS DISTINCT FROM OLD.helpful_count
     OR NEW.flagged_count IS DISTINCT FROM OLD.flagged_count THEN
    RAISE EXCEPTION 'Not allowed to change protected review fields' USING ERRCODE = '42501';
  END IF;
  RETURN NEW;
END $$;

DROP TRIGGER IF EXISTS guard_review_update ON public.reviews;
CREATE TRIGGER guard_review_update BEFORE UPDATE ON public.reviews
  FOR EACH ROW EXECUTE FUNCTION public.guard_review_update();

-- 3. roster_submissions: users can only file pending, unreviewed submissions --
DROP POLICY IF EXISTS "roster_submissions: self insert" ON public.roster_submissions;
CREATE POLICY "roster_submissions: self insert" ON public.roster_submissions
  FOR INSERT TO authenticated
  WITH CHECK (
    auth.uid() = user_id
    AND status = 'pending'
    AND reviewed_by IS NULL
    AND reviewed_at IS NULL
    AND admin_notes IS NULL
  );

-- 4. Counter RPCs: same signature (frontend unchanged), but p_delta is ignored
--    and counts are recomputed from review_votes. Auth required.
CREATE OR REPLACE FUNCTION public.increment_helpful_count(p_review_id uuid, p_delta integer)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'auth required' USING ERRCODE = '42501'; END IF;
  UPDATE public.reviews r
     SET helpful_count = (SELECT count(*) FROM public.review_votes v
                          WHERE v.review_id = r.id AND v.vote_type = 'helpful')
   WHERE r.id = p_review_id;
END $$;

CREATE OR REPLACE FUNCTION public.increment_flagged_count(p_review_id uuid, p_delta integer)
RETURNS void LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF auth.uid() IS NULL THEN RAISE EXCEPTION 'auth required' USING ERRCODE = '42501'; END IF;
  UPDATE public.reviews r
     SET flagged_count = (SELECT count(*) FROM public.review_votes v
                          WHERE v.review_id = r.id AND v.vote_type = 'flag')
   WHERE r.id = p_review_id;
END $$;

-- 5. Function EXECUTE grants -------------------------------------------------
REVOKE EXECUTE ON FUNCTION
  public.handle_new_user(),
  public.handle_review_aggregate_refresh(),
  public.refresh_program_aggregates(integer),
  public.rls_auto_enable(),
  public.increment_helpful_count(uuid, integer),
  public.increment_flagged_count(uuid, integer)
FROM PUBLIC, anon, authenticated;

GRANT EXECUTE ON FUNCTION
  public.increment_helpful_count(uuid, integer),
  public.increment_flagged_count(uuid, integer)
TO authenticated;
-- Invoker trigger functions (set_updated_at, guard_*) must stay executable by API roles.
-- is_current_user_admin() stays callable: RLS policies evaluate it as the caller.

-- 6. search_path lint --------------------------------------------------------
ALTER FUNCTION public.handle_new_user() SET search_path = public;
ALTER FUNCTION public.refresh_program_aggregates(integer) SET search_path = public;
ALTER FUNCTION public.set_updated_at() SET search_path = public;

-- 7. Views run with the caller's permissions ---------------------------------
ALTER VIEW public.v_school_profile SET (security_invoker = true);
ALTER VIEW public.v_sports_directory SET (security_invoker = true);
ALTER VIEW public.distinct_sports SET (security_invoker = true);

-- 8. Avatars (frontend expects profiles.avatar_url + public 'avatars' bucket) -
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS avatar_url text;

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
VALUES ('avatars', 'avatars', true, 2097152, ARRAY['image/png','image/jpeg','image/webp','image/gif'])
ON CONFLICT (id) DO NOTHING;

DROP POLICY IF EXISTS "avatars: owner insert" ON storage.objects;
DROP POLICY IF EXISTS "avatars: owner update" ON storage.objects;
DROP POLICY IF EXISTS "avatars: owner delete" ON storage.objects;
CREATE POLICY "avatars: owner insert" ON storage.objects FOR INSERT TO authenticated
  WITH CHECK (bucket_id = 'avatars' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "avatars: owner update" ON storage.objects FOR UPDATE TO authenticated
  USING (bucket_id = 'avatars' AND (storage.foldername(name))[1] = auth.uid()::text)
  WITH CHECK (bucket_id = 'avatars' AND (storage.foldername(name))[1] = auth.uid()::text);
CREATE POLICY "avatars: owner delete" ON storage.objects FOR DELETE TO authenticated
  USING (bucket_id = 'avatars' AND (storage.foldername(name))[1] = auth.uid()::text);

-- 9. Welcome email only on actual confirmation (P-006) ------------------------
DROP TRIGGER IF EXISTS on_email_confirmed ON auth.users;
CREATE TRIGGER on_email_confirmed AFTER UPDATE ON auth.users
  FOR EACH ROW
  WHEN (OLD.email_confirmed_at IS NULL AND NEW.email_confirmed_at IS NOT NULL)
  EXECUTE FUNCTION supabase_functions.http_request(
    'https://bnyowpthjooswdgqolhm.supabase.co/functions/v1/send-welcome-email',
    'POST', '{"Content-Type": "application/json"}', '{}', '5000');

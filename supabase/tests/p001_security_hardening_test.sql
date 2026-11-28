-- Run AFTER the migration inside a rolled-back transaction (see PR description). Uses tlr fixture user IDs.
CREATE TEMP TABLE _t(name text, result text);
GRANT ALL ON _t TO PUBLIC;

CREATE OR REPLACE FUNCTION pg_temp.as_user(uid text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
  PERFORM set_config('role', 'authenticated', true);
END $$;

-- T1 pending user cannot self-promote
DO $$ BEGIN
  PERFORM pg_temp.as_user('60616b15-8a97-4219-93a3-4f99b147dbbf');
  BEGIN
    UPDATE public.profiles SET is_admin = true WHERE id = '60616b15-8a97-4219-93a3-4f99b147dbbf';
    INSERT INTO _t VALUES ('T1 self-promote blocked', 'FAIL: update succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T1 self-promote blocked', 'PASS: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T2 user can still edit own name/sport
DO $$ DECLARE n int; BEGIN
  PERFORM pg_temp.as_user('60616b15-8a97-4219-93a3-4f99b147dbbf');
  UPDATE public.profiles SET full_name = 'Test', graduation_year = 2027 WHERE id = '60616b15-8a97-4219-93a3-4f99b147dbbf';
  GET DIAGNOSTICS n = ROW_COUNT;
  INSERT INTO _t VALUES ('T2 normal profile edit', CASE WHEN n = 1 THEN 'PASS' ELSE 'FAIL rows=' || n END);
  RESET role;
END $$;

-- T3 approved user changing sport goes back to pending
DO $$ DECLARE st text; BEGIN
  PERFORM pg_temp.as_user('7efbc5a9-8777-41a7-8e7d-8990f4748b93');
  UPDATE public.profiles SET sport = 'Soccer' WHERE id = '7efbc5a9-8777-41a7-8e7d-8990f4748b93';
  RESET role;
  SELECT verification_status INTO st FROM public.profiles WHERE id = '7efbc5a9-8777-41a7-8e7d-8990f4748b93';
  INSERT INTO _t VALUES ('T3 affiliation change resets verification', CASE WHEN st = 'pending' THEN 'PASS' ELSE 'FAIL ' || st END);
END $$;

-- T4 approved user cannot review a different school
DO $$ BEGIN
  PERFORM pg_temp.as_user('7b126f1d-eef0-4c7c-807e-a43bc9c6c09a');
  BEGIN
    INSERT INTO public.reviews (school_id, user_id, sport, gender, facilities_rating, coaching_rating, balance_rating, support_rating, culture_rating, equity_rating)
    VALUES (1, '7b126f1d-eef0-4c7c-807e-a43bc9c6c09a', 'Football Men''s', 'Men''s', 3,3,3,3,3,3);
    INSERT INTO _t VALUES ('T4 other-school review blocked', 'FAIL: insert succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T4 other-school review blocked', 'PASS: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T5 approved user can review own school+sport (suffix-normalized)
DO $$ BEGIN
  PERFORM pg_temp.as_user('7b126f1d-eef0-4c7c-807e-a43bc9c6c09a');
  BEGIN
    INSERT INTO public.reviews (school_id, user_id, sport, gender, facilities_rating, coaching_rating, balance_rating, support_rating, culture_rating, equity_rating)
    VALUES (956, '7b126f1d-eef0-4c7c-807e-a43bc9c6c09a', 'Football Men''s', 'Men''s', 4,4,4,4,4,4);
    INSERT INTO _t VALUES ('T5 own-program review allowed', 'PASS');
  EXCEPTION WHEN OTHERS THEN INSERT INTO _t VALUES ('T5 own-program review allowed', 'FAIL: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T6 cannot self-approve on insert
DO $$ BEGIN
  PERFORM pg_temp.as_user('d1edda4a-8c0f-45e0-912a-282160539fd1');
  BEGIN
    INSERT INTO public.reviews (school_id, user_id, sport, gender, facilities_rating, coaching_rating, balance_rating, support_rating, culture_rating, equity_rating, moderation_status)
    VALUES (937, 'd1edda4a-8c0f-45e0-912a-282160539fd1', 'Football', 'Women''s', 5,5,5,5,5,5, 'approved');
    INSERT INTO _t VALUES ('T6 self-approved review blocked', 'FAIL: insert succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T6 self-approved review blocked', 'PASS: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T7 anon cannot call counter RPC
DO $$ BEGIN
  PERFORM set_config('role', 'anon', true);
  BEGIN
    PERFORM public.increment_helpful_count((SELECT id FROM public.reviews LIMIT 1), 1000);
    INSERT INTO _t VALUES ('T7 anon RPC blocked', 'FAIL: call succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T7 anon RPC blocked', 'PASS: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T8 authenticated RPC ignores p_delta and recomputes from votes
DO $$ DECLARE rid uuid; c int; v int; BEGIN
  SELECT id INTO rid FROM public.reviews WHERE moderation_status = 'approved' LIMIT 1;
  PERFORM pg_temp.as_user('60616b15-8a97-4219-93a3-4f99b147dbbf');
  PERFORM public.increment_helpful_count(rid, 1000);
  RESET role;
  SELECT helpful_count INTO c FROM public.reviews WHERE id = rid;
  SELECT count(*) INTO v FROM public.review_votes WHERE review_id = rid AND vote_type = 'helpful';
  INSERT INTO _t VALUES ('T8 RPC delta ignored', CASE WHEN c = v THEN 'PASS count=' || c ELSE 'FAIL count=' || c || ' votes=' || v END);
END $$;

-- T9 user cannot bump counters on own pending review
DO $$ DECLARE rid uuid; n int; c int; BEGIN
  SELECT id INTO rid FROM public.reviews WHERE user_id = '7b126f1d-eef0-4c7c-807e-a43bc9c6c09a' AND moderation_status = 'pending' LIMIT 1;
  PERFORM pg_temp.as_user('7b126f1d-eef0-4c7c-807e-a43bc9c6c09a');
  BEGIN
    UPDATE public.reviews SET helpful_count = 999 WHERE id = rid;
    GET DIAGNOSTICS n = ROW_COUNT;
    RESET role;
    SELECT helpful_count INTO c FROM public.reviews WHERE id = rid;
    INSERT INTO _t VALUES ('T9 counter tamper blocked', CASE WHEN c = 0 THEN 'PASS (rows=' || n || ', no own-row visibility)' ELSE 'FAIL count=' || c END);
  EXCEPTION WHEN insufficient_privilege THEN RESET role; INSERT INTO _t VALUES ('T9 counter tamper blocked', 'PASS: ' || SQLERRM);
  END;
END $$;

-- T9b guard trigger itself blocks counter change when row is visible (simulate via admin-less own-row policy)
DO $$ DECLARE rid uuid; BEGIN
  SELECT id INTO rid FROM public.reviews WHERE user_id = '7b126f1d-eef0-4c7c-807e-a43bc9c6c09a' AND moderation_status = 'pending' LIMIT 1;
  CREATE POLICY _tmp_self_read ON public.reviews FOR SELECT TO authenticated USING (auth.uid() = user_id);
  PERFORM pg_temp.as_user('7b126f1d-eef0-4c7c-807e-a43bc9c6c09a');
  BEGIN
    UPDATE public.reviews SET helpful_count = 999 WHERE id = rid;
    INSERT INTO _t VALUES ('T9b guard trigger', 'FAIL: update succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T9b guard trigger', 'PASS: ' || SQLERRM);
  END;
  BEGIN
    UPDATE public.reviews SET review_text = 'edited' WHERE id = rid;
    INSERT INTO _t VALUES ('T9c author text edit', 'PASS');
  EXCEPTION WHEN OTHERS THEN INSERT INTO _t VALUES ('T9c author text edit', 'FAIL: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T10 anon can still read the public views (security_invoker)
DO $$ DECLARE a int; b int; c int; BEGIN
  PERFORM set_config('role', 'anon', true);
  SELECT count(*) INTO a FROM public.v_school_profile;
  SELECT count(*) INTO b FROM public.v_sports_directory;
  SELECT count(*) INTO c FROM public.distinct_sports;
  RESET role;
  INSERT INTO _t VALUES ('T10 anon view reads', format('schools=%s directory=%s sports=%s', a, b, c));
END $$;

-- T11 roster submission cannot be self-approved
DO $$ BEGIN
  PERFORM pg_temp.as_user('60616b15-8a97-4219-93a3-4f99b147dbbf');
  BEGIN
    INSERT INTO public.roster_submissions (user_id, school_id, sport, gender, status) VALUES ('60616b15-8a97-4219-93a3-4f99b147dbbf', 1, 'Football', 'Men', 'approved');
    INSERT INTO _t VALUES ('T11 self-approved roster blocked', 'FAIL: insert succeeded');
  EXCEPTION WHEN insufficient_privilege THEN INSERT INTO _t VALUES ('T11 self-approved roster blocked', 'PASS: ' || SQLERRM);
  END;
  RESET role;
END $$;

-- T12 SQL editor / owner can still set admin
DO $$ BEGIN
  UPDATE public.profiles SET is_admin = true WHERE id = '60616b15-8a97-4219-93a3-4f99b147dbbf';
  INSERT INTO _t VALUES ('T12 owner can grant admin', 'PASS');
EXCEPTION WHEN OTHERS THEN INSERT INTO _t VALUES ('T12 owner can grant admin', 'FAIL: ' || SQLERRM);
END $$;

-- T13 bucket exists
INSERT INTO _t SELECT 'T13 avatars bucket', CASE WHEN count(*) = 1 THEN 'PASS' ELSE 'FAIL' END FROM storage.buckets WHERE id = 'avatars';

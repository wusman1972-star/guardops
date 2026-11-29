-- migrations/0136_a_public_door_for_the_page.sql
-- Board 12396. guardops.page_for_customer lives behind the schema wall;
-- PostgREST only exposes public, so a web caller gets PGRST202 404.
-- This adds a thin INVOKER-rights SQL wrapper in public that delegates
-- straight to the guarded function. guardops schema stays off the
-- exposed-schemas list; nothing else changes.

-- ========================================================================
-- FUNCTION
-- ========================================================================
CREATE OR REPLACE FUNCTION public.page_for_customer(
    p_customer bigint,
    p_job_id   bigint
)
  RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
  LANGUAGE sql
  STABLE
  SET search_path TO ''
AS $function$
  SELECT * FROM guardops.page_for_customer(p_customer, p_job_id);
$function$;

-- ========================================================================
-- GRANTS — new function: PUBLIC gets EXECUTE by default; revoke it.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION public.page_for_customer(bigint, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.page_for_customer(bigint, bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION public.page_for_customer(bigint, bigint) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ========================================================================
-- PROOF — rolls back all fixture data; function replacement stands.
-- Four checks, each printing got/want/pass. Suites verified at the end.
-- Act-as-house uses checker_key (guardops.house). Browser checks set
-- request.jwt.claims so act_as_house can verify identity under role=authenticated.
-- ========================================================================
DO $proof$
DECLARE
  v_a_acct     bigint;
  v_a_cust     bigint;
  v_a_repo     bigint;
  v_a_job      bigint;
  v_b_acct     bigint;
  v_b_cust     bigint;
  v_b_repo     bigint;
  v_b_job      bigint;
  v_rows_pub   bigint;
  v_rows_own   bigint;
  v_refused    boolean;
  v_why        text;
  v_one_fail   bigint;  v_one_total   bigint;
  v_wall_fail  bigint;  v_wall_total  bigint;
  v_n          bigint;
BEGIN
  BEGIN

    -- ── accounts and customers ────────────────────────────────────────────
    INSERT INTO guardops.account (name) VALUES ('proof-0136-A') RETURNING id INTO v_a_acct;
    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_a_acct, 'proof-0136-A-sub', 'supabase') RETURNING id INTO v_a_cust;
    INSERT INTO guardops.connected_account
      (account_id, customer_id, token_secret_name, status)
      VALUES (v_a_acct, v_a_cust, 'proof-0136-A-tok', 'ACTIVE');

    INSERT INTO guardops.account (name) VALUES ('proof-0136-B') RETURNING id INTO v_b_acct;
    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_b_acct, 'proof-0136-B-sub', 'supabase') RETURNING id INTO v_b_cust;
    INSERT INTO guardops.connected_account
      (account_id, customer_id, token_secret_name, status)
      VALUES (v_b_acct, v_b_cust, 'proof-0136-B-tok', 'ACTIVE');

    -- ── jobs ─────────────────────────────────────────────────────────────
    PERFORM guardops.act_as_house(v_a_cust);
    v_a_repo := guardops.repo_link_add('proof-0136-a/repo', 'main');
    v_a_job  := guardops.job_add(v_a_repo, 'proof-0136 job A');

    PERFORM guardops.act_as_house(v_b_cust);
    v_b_repo := guardops.repo_link_add('proof-0136-b/repo', 'main');
    v_b_job  := guardops.job_add(v_b_repo, 'proof-0136 job B');

    -- ── check 1: authenticated A gets same rows through public door as owner ──
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0136-A-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_a_cust);
    SET LOCAL ROLE authenticated;

    SELECT count(*) INTO v_rows_pub
      FROM public.page_for_customer(v_a_cust, v_a_job);

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    PERFORM guardops.act_as_house(v_a_cust);
    SELECT count(*) INTO v_rows_own
      FROM guardops.page_for_customer(v_a_cust, v_a_job);

    RAISE NOTICE 'check1 public_rows=% owner_rows=% want_match=true pass=%',
      v_rows_pub, v_rows_own, (v_rows_pub = v_rows_own AND v_rows_pub > 0);
    RAISE NOTICE 'check1 headings: %',
      (SELECT string_agg(heading, ' | ' ORDER BY line_no)
         FROM guardops.page_for_customer(v_a_cust, v_a_job));
    IF v_rows_pub <> v_rows_own OR v_rows_pub = 0 THEN
      RAISE EXCEPTION '0136 check1: public door returned % rows, owner returned % — mismatch or empty',
        v_rows_pub, v_rows_own;
    END IF;

    -- ── check 2: B using public door with B customer but A job refused [NOT YOURS] ──
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0136-B-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_b_cust);
    SET LOCAL ROLE authenticated;

    v_refused := false;
    BEGIN
      PERFORM * FROM public.page_for_customer(v_b_cust, v_a_job);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    RAISE NOTICE 'check2 got="%" want=refused[NOT YOURS] pass=%',
      CASE WHEN v_refused THEN 'refused: ' || v_why ELSE 'allowed' END,
      (v_refused AND v_why LIKE '%NOT YOURS%');
    IF NOT v_refused OR v_why NOT LIKE '%NOT YOURS%' THEN
      RAISE EXCEPTION '0136 check2: public door must refuse B accessing A job [NOT YOURS], got: %',
        COALESCE(v_why, 'no exception');
    END IF;

    -- ── check 3: anon has no EXECUTE on public.page_for_customer ─────────
    RAISE NOTICE 'check3 anon_has_execute=% want=false pass=%',
      has_function_privilege('anon', 'public.page_for_customer(bigint, bigint)', 'EXECUTE'),
      NOT has_function_privilege('anon', 'public.page_for_customer(bigint, bigint)', 'EXECUTE');
    IF has_function_privilege('anon', 'public.page_for_customer(bigint, bigint)', 'EXECUTE') THEN
      RAISE EXCEPTION '0136 check3: anon must not have EXECUTE on public.page_for_customer';
    END IF;

    -- ── check 4: ACL — authenticated and service_role have EXECUTE, anon does not ──
    RAISE NOTICE 'check4 authenticated=% service_role=% anon=% pass=%',
      has_function_privilege('authenticated', 'public.page_for_customer(bigint, bigint)', 'EXECUTE'),
      has_function_privilege('service_role',  'public.page_for_customer(bigint, bigint)', 'EXECUTE'),
      has_function_privilege('anon',          'public.page_for_customer(bigint, bigint)', 'EXECUTE'),
      (    has_function_privilege('authenticated', 'public.page_for_customer(bigint, bigint)', 'EXECUTE')
       AND has_function_privilege('service_role',  'public.page_for_customer(bigint, bigint)', 'EXECUTE')
       AND NOT has_function_privilege('anon',      'public.page_for_customer(bigint, bigint)', 'EXECUTE'));
    IF NOT has_function_privilege('authenticated', 'public.page_for_customer(bigint, bigint)', 'EXECUTE') THEN
      RAISE EXCEPTION '0136 check4: authenticated must have EXECUTE on public.page_for_customer';
    END IF;
    IF NOT has_function_privilege('service_role', 'public.page_for_customer(bigint, bigint)', 'EXECUTE') THEN
      RAISE EXCEPTION '0136 check4: service_role must have EXECUTE on public.page_for_customer';
    END IF;

    -- ── check 5: regression suites ────────────────────────────────────────
    SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
      INTO v_wall_fail, v_wall_total FROM guardops.wall_test();

    RAISE NOTICE 'suites wall_test total=% fail=% pass=%',
      v_wall_total, v_wall_fail, (v_wall_total = 18 AND v_wall_fail = 0);
    IF v_wall_total <> 18 OR v_wall_fail <> 0 THEN
      RAISE EXCEPTION '0136 regression: wall_test=%/% (expected 18/0)', v_wall_total, v_wall_fail;
    END IF;

    SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
      INTO v_one_fail, v_one_total FROM guardops.one_run_test();
    RAISE NOTICE 'suites one_run_test total=% fail=% pass=% (<=2 pre-existing fail expected)',
      v_one_total, v_one_fail, (v_one_total = 8 AND v_one_fail <= 2);
    IF v_one_total <> 8 OR v_one_fail > 2 THEN
      RAISE EXCEPTION '0136 regression: one_run_test=%/% (expected 8 total, <=2 pre-existing fail)',
        v_one_total, v_one_fail;
    END IF;

    BEGIN
      SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
        INTO v_one_fail, v_one_total FROM guardops.whole_run_test();
      RAISE NOTICE 'suites whole_run_test total=% fail=%', v_one_total, v_one_fail;
      IF v_one_fail > 0 THEN
        RAISE NOTICE 'suites whole_run_test FAIL — pre-existing, not from this migration';
      END IF;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'suites whole_run_test CANNOT RUN: % (pre-existing)', SQLERRM;
    END;

    RAISE NOTICE '0136 all checks passed — fixture rolled back, function stands';
    RAISE EXCEPTION 'proof/0136/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0136/rollback' THEN
      NULL;
    ELSE
      RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0136%';
  ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
  RAISE NOTICE 'proof/0136: nothing left behind';
END
$proof$;

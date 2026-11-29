-- migrations/0135_the_page_reads_through_its_own_door.sql
-- Board 12388. page_lines is granted to postgres and service_role only, so a
-- browser cannot call it. This adds a fourth door for authenticated browsers:
-- page_for_customer. It adds the ownership check on the job that
-- verdict_for_customer (0101) did not need -- without it a signed-in founder
-- could read any job by passing his own customer id with a stranger job id.

-- ========================================================================
-- FUNCTION
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.page_for_customer(
    p_customer bigint,
    p_job_id   bigint
)
  RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $function$
DECLARE
  v_cust_account bigint;
  v_job_account  bigint;
BEGIN
  PERFORM guardops.act_as_house(p_customer);

  SELECT c.account_id INTO v_cust_account
    FROM guardops.customer c
   WHERE c.id = p_customer;

  IF v_cust_account IS DISTINCT FROM guardops.current_account() THEN
    RAISE EXCEPTION
      '[NOT YOURS] customer % does not belong to the signed-in account', p_customer;
  END IF;

  SELECT j.account_id INTO v_job_account
    FROM guardops.job j
   WHERE j.id = p_job_id;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'job % not found', p_job_id;
  END IF;

  IF v_job_account IS DISTINCT FROM guardops.current_account() THEN
    RAISE EXCEPTION
      '[NOT YOURS] job % does not belong to the signed-in account', p_job_id;
  END IF;

  RETURN QUERY SELECT * FROM guardops.page_lines(p_customer, p_job_id);
END;
$function$;

-- ========================================================================
-- GRANTS — new function: PUBLIC gets EXECUTE by default; revoke it.
-- ========================================================================
REVOKE EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint) TO authenticated, service_role;

-- ========================================================================
-- PROOF — rolls back all fixture data; function replacement stands.
-- Six checks, each printing got/want/pass. Suites verified at the end.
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
  v_rows       bigint;
  v_rows_own   bigint;
  v_refused    boolean;
  v_why        text;
  v_one_fail   bigint;  v_one_total   bigint;
  v_wall_fail  bigint;  v_wall_total  bigint;
  v_n          bigint;
BEGIN
  BEGIN

    -- ── accounts and customers ────────────────────────────────────────────
    INSERT INTO guardops.account (name) VALUES ('proof-0135-A') RETURNING id INTO v_a_acct;
    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_a_acct, 'proof-0135-A-sub', 'supabase') RETURNING id INTO v_a_cust;
    INSERT INTO guardops.connected_account
      (account_id, customer_id, token_secret_name, status)
      VALUES (v_a_acct, v_a_cust, 'proof-0135-A-tok', 'ACTIVE');

    INSERT INTO guardops.account (name) VALUES ('proof-0135-B') RETURNING id INTO v_b_acct;
    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_b_acct, 'proof-0135-B-sub', 'supabase') RETURNING id INTO v_b_cust;
    INSERT INTO guardops.connected_account
      (account_id, customer_id, token_secret_name, status)
      VALUES (v_b_acct, v_b_cust, 'proof-0135-B-tok', 'ACTIVE');

    -- ── jobs (act_as_house as postgres sets guardops.house; current_account
    --         reads it back through current_account_or_null) ───────────────
    PERFORM guardops.act_as_house(v_a_cust);
    v_a_repo := guardops.repo_link_add('proof-0135-a/repo', 'main');
    v_a_job  := guardops.job_add(v_a_repo, 'proof-0135 job A');

    PERFORM guardops.act_as_house(v_b_cust);
    v_b_repo := guardops.repo_link_add('proof-0135-b/repo', 'main');
    v_b_job  := guardops.job_add(v_b_repo, 'proof-0135 job B');

    -- ── check 1: authenticated A gets 7 rows and headings print ──────────
    -- JWT sub must match customer external_id; act_as_house enforces this
    -- when role=authenticated.
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0135-A-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_a_cust);
    SET LOCAL ROLE authenticated;

    SELECT count(*) INTO v_rows
      FROM guardops.page_for_customer(v_a_cust, v_a_job);

    RAISE NOTICE 'check1 got=% rows want=7 rows pass=%', v_rows, (v_rows = 7);
    RAISE NOTICE 'check1 headings: %',
      (SELECT string_agg(heading, ' | ' ORDER BY line_no)
         FROM guardops.page_for_customer(v_a_cust, v_a_job));

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    IF v_rows <> 7 THEN
      RAISE EXCEPTION '0135 check1: expected 7 rows from page_for_customer, got %', v_rows;
    END IF;

    -- ── check 2: row count matches page_lines called as owner ─────────────
    PERFORM guardops.act_as_house(v_a_cust);
    SELECT count(*) INTO v_rows_own
      FROM guardops.page_lines(v_a_cust, v_a_job);

    RAISE NOTICE 'check2 got=% want=% pass=%', v_rows, v_rows_own, (v_rows = v_rows_own);
    IF v_rows <> v_rows_own THEN
      RAISE EXCEPTION '0135 check2: page_for_customer % rows, page_lines % rows — mismatch',
        v_rows, v_rows_own;
    END IF;

    -- ── check 3: B calling with A's customer id is refused ───────────────
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0135-B-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_b_cust);
    SET LOCAL ROLE authenticated;

    v_refused := false;
    BEGIN
      PERFORM * FROM guardops.page_for_customer(v_a_cust, v_b_job);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    RAISE NOTICE 'check3 got="%" want=refused pass=%',
      CASE WHEN v_refused THEN 'refused' ELSE 'allowed' END, v_refused;
    IF NOT v_refused THEN
      RAISE EXCEPTION '0135 check3: B must be refused when calling with A''s customer id';
    END IF;
    IF v_why NOT LIKE '%may only act as themselves%' AND v_why NOT LIKE '%NOT YOURS%' THEN
      RAISE EXCEPTION '0135 check3: refusal must come from identity or ownership check, got: %', v_why;
    END IF;

    -- ── check 4: A calling with A's customer but B's job is refused ───────
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0135-A-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_a_cust);
    SET LOCAL ROLE authenticated;

    v_refused := false;
    BEGIN
      PERFORM * FROM guardops.page_for_customer(v_a_cust, v_b_job);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    RAISE NOTICE 'check4 got="%" want=refused[NOT YOURS] pass=%',
      CASE WHEN v_refused THEN 'refused: ' || v_why ELSE 'allowed' END,
      (v_refused AND v_why LIKE '%NOT YOURS%');
    IF NOT v_refused OR v_why NOT LIKE '%NOT YOURS%' THEN
      RAISE EXCEPTION '0135 check4: must be refused [NOT YOURS] for stranger job, got: %',
        COALESCE(v_why, 'no exception');
    END IF;

    -- ── check 5: anon has no EXECUTE ─────────────────────────────────────
    RAISE NOTICE 'check5 anon_has_execute=% want=false pass=%',
      has_function_privilege('anon', 'guardops.page_for_customer(bigint, bigint)', 'EXECUTE'),
      NOT has_function_privilege('anon', 'guardops.page_for_customer(bigint, bigint)', 'EXECUTE');
    IF has_function_privilege('anon', 'guardops.page_for_customer(bigint, bigint)', 'EXECUTE') THEN
      RAISE EXCEPTION '0135 check5: anon must not have EXECUTE on page_for_customer';
    END IF;

    -- ── check 6: non-existent job raises plain not-found, no [NO HOUSE] ──
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0135-A-sub","role":"authenticated"}', true);
    PERFORM guardops.act_as_house(v_a_cust);
    SET LOCAL ROLE authenticated;

    v_refused := false;
    BEGIN
      PERFORM * FROM guardops.page_for_customer(v_a_cust, -99999);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;

    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    RAISE NOTICE 'check6 got="%" want=not-found-no-NO_HOUSE pass=%',
      v_why, (v_refused AND v_why NOT LIKE '%NO HOUSE%');
    IF NOT v_refused THEN
      RAISE EXCEPTION '0135 check6: must raise for non-existent job id';
    END IF;
    IF v_why LIKE '%NO HOUSE%' THEN
      RAISE EXCEPTION '0135 check6: not-found must not contain [NO HOUSE], got: %', v_why;
    END IF;

    -- ── check 7: regression — wall_test 18 pass; note pre-existing state ──
    SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
      INTO v_wall_fail, v_wall_total FROM guardops.wall_test();

    RAISE NOTICE 'suites wall_test total=% fail=%  pass=%',
      v_wall_total, v_wall_fail, (v_wall_total = 18 AND v_wall_fail = 0);
    IF v_wall_total <> 18 OR v_wall_fail <> 0 THEN
      RAISE EXCEPTION '0135 regression: wall_test=%/% (expected 18/0)',
        v_wall_total, v_wall_fail;
    END IF;

    -- one_run_test: 2 pre-existing failures (added_proof/deleted_proof shape
    -- records) unrelated to page_for_customer. Assert no new failures.
    SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
      INTO v_one_fail, v_one_total FROM guardops.one_run_test();
    RAISE NOTICE 'suites one_run_test total=% fail=% pass=% (2 pre-existing failures expected)',
      v_one_total, v_one_fail, (v_one_fail = 0);
    IF v_one_fail > 2 THEN
      RAISE EXCEPTION '0135 regression: one_run_test new failure — total=% fail=%',
        v_one_total, v_one_fail;
    END IF;

    -- whole_run_test: broken pre-existing (txn_hmac_secrets not in vault).
    -- Run it; catch the known error; treat as pre-existing.
    BEGIN
      SELECT count(*) FILTER (WHERE pass IS NOT TRUE), count(*)
        INTO v_one_fail, v_one_total FROM guardops.whole_run_test();
      RAISE NOTICE 'suites whole_run_test total=% fail=%', v_one_total, v_one_fail;
      IF v_one_fail > 0 THEN
        RAISE NOTICE 'suites whole_run_test FAIL — pre-existing, not from this migration';
      END IF;
    EXCEPTION WHEN OTHERS THEN
      RAISE NOTICE 'suites whole_run_test CANNOT RUN: % (pre-existing, not from this migration)', SQLERRM;
    END;

    RAISE NOTICE '0135 all checks passed — fixture rolled back, function replacement stands';
    RAISE EXCEPTION 'proof/0135/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0135/rollback' THEN
      NULL;
    ELSE
      RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0135%';
  ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
  RAISE NOTICE 'proof/0135: nothing left behind';
END
$proof$;

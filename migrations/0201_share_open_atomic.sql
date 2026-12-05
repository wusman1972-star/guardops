-- migrations/0201_share_open_atomic.sql
-- Board 13006. share_open had a two-step check-then-stamp that left a window
-- where a revoke between SELECT and UPDATE would still let the open through.
-- Fix: combine into one UPDATE … RETURNING so the liveness check and the
-- open_count increment are atomic. If the UPDATE touches zero rows the code
-- is unknown, revoked, or expired — return nothing, same as before.

CREATE OR REPLACE FUNCTION guardops.share_open(p_code text)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_hash        text;
  v_job_id      bigint;
  v_customer_id bigint;
  v_job_acct    bigint;
BEGIN
  IF p_code IS NULL OR pg_catalog.length(pg_catalog.btrim(p_code)) = 0 THEN
    RETURN;
  END IF;

  v_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.convert_to(p_code, 'UTF8'), 'sha256'),
    'hex'
  );

  -- Single statement: liveness check and stamp are inseparable.
  UPDATE guardops.report_share
     SET last_opened_at = clock_timestamp(),
         open_count     = open_count + 1
   WHERE token_hash = v_hash
     AND revoked_at IS NULL
     AND (dies_at IS NULL OR dies_at > clock_timestamp())
  RETURNING job_id, customer_id INTO v_job_id, v_customer_id;

  IF NOT FOUND THEN
    RETURN;
  END IF;

  SELECT j.account_id INTO v_job_acct
    FROM guardops.job j WHERE j.id = v_job_id;

  PERFORM guardops.mint_house(v_job_acct);

  RETURN QUERY SELECT * FROM guardops.page_lines(v_customer_id, v_job_id);
END
$fn$;

-- Re-assert grants; CREATE OR REPLACE may reset ACL in some paths.
REVOKE EXECUTE ON FUNCTION guardops.share_open(text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.share_open(text) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ── Proof ────────────────────────────────────────────────────────────────────
-- Tests the core logic (atomic update) as service_role.
-- Role-switching behaviour was already proven in 0199. All fixture rows roll back.

DO $proof$
DECLARE
  v_acct_id      bigint;
  v_cust_id      bigint;
  v_job_id       bigint;
  v_auth_uid     uuid;
  v_code         text;
  v_hash         text;
  v_share_id     bigint;
  v_why          text;
  v_rows         bigint;
  v_open_count   integer;
  v_code_exp     text;
  v_hash_exp     text;
  v_share_id_exp bigint;
BEGIN
  BEGIN
    INSERT INTO guardops.account (name) VALUES ('proof-0201') RETURNING id INTO v_acct_id;

    v_auth_uid := extensions.gen_random_uuid();
    INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
      VALUES (v_acct_id, 'proof-0201-ext', 'supabase', v_auth_uid)
      RETURNING id INTO v_cust_id;

    INSERT INTO guardops.connected_account (account_id, customer_id, token_secret_name, status)
      VALUES (v_acct_id, v_cust_id, 'proof-0201-tok', 'ACTIVE');

    INSERT INTO guardops.job (what_for, account_id)
      VALUES ('proof-0201 job', v_acct_id)
      RETURNING id INTO v_job_id;

    -- make a live link (as authenticated caller)
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_why := NULL;
    BEGIN
      SELECT guardops.share_make(v_job_id, v_cust_id, NULL) INTO v_code;
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    IF v_code IS NULL OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 setup: share_make failed: %', coalesce(v_why, 'null code');
    END IF;

    v_hash := pg_catalog.encode(
      extensions.digest(pg_catalog.convert_to(v_code, 'UTF8'), 'sha256'), 'hex');
    SELECT rs.id INTO v_share_id
      FROM guardops.report_share rs WHERE rs.token_hash = v_hash;

    -- ── proof (a): valid open → rows returned and open_count incremented ────
    v_rows := 0; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows FROM guardops.share_open(v_code);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;

    SELECT rs.open_count INTO v_open_count
      FROM guardops.report_share rs WHERE rs.id = v_share_id;

    RAISE NOTICE 'proof/a valid open: rows=% open_count=% error=% pass=%',
      v_rows, v_open_count, v_why, (v_rows > 0 AND v_open_count = 1 AND v_why IS NULL);
    IF v_rows <= 0 OR v_open_count <> 1 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 proof/a: expected rows>0 and open_count=1, got rows=% open_count=% error=%',
        v_rows, v_open_count, v_why;
    END IF;

    -- ── proof (b): revoke, then open → 0 rows, open_count stays at 1 ────────
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_why := NULL;
    BEGIN
      PERFORM public.share_revoke(v_share_id);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    IF v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 proof/b: revoke failed: %', v_why;
    END IF;

    v_rows := -1; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows FROM guardops.share_open(v_code);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;

    SELECT rs.open_count INTO v_open_count
      FROM guardops.report_share rs WHERE rs.id = v_share_id;

    RAISE NOTICE 'proof/b after revoke: rows=% open_count=% error=% pass=%',
      v_rows, v_open_count, v_why, (v_rows = 0 AND v_open_count = 1 AND v_why IS NULL);
    IF v_rows <> 0 OR v_open_count <> 1 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 proof/b: revoked open must return 0 rows and not increment count, got rows=% open_count=% error=%',
        v_rows, v_open_count, v_why;
    END IF;

    -- ── proof (c): dies_at in the past → 0 rows, open_count not incremented ──
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_why := NULL;
    BEGIN
      SELECT guardops.share_make(v_job_id, v_cust_id, NULL) INTO v_code_exp;
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    IF v_code_exp IS NULL OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 proof/c setup: share_make failed: %', coalesce(v_why, 'null code');
    END IF;

    v_hash_exp := pg_catalog.encode(
      extensions.digest(pg_catalog.convert_to(v_code_exp, 'UTF8'), 'sha256'), 'hex');
    SELECT rs.id INTO v_share_id_exp
      FROM guardops.report_share rs WHERE rs.token_hash = v_hash_exp;

    -- backdate dies_at so it is already expired
    UPDATE guardops.report_share
       SET dies_at = clock_timestamp() - interval '1 second'
     WHERE id = v_share_id_exp;

    v_rows := -1; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows FROM guardops.share_open(v_code_exp);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;

    SELECT rs.open_count INTO v_open_count
      FROM guardops.report_share rs WHERE rs.id = v_share_id_exp;

    RAISE NOTICE 'proof/c expired: rows=% open_count=% error=% pass=%',
      v_rows, v_open_count, v_why, (v_rows = 0 AND v_open_count = 0 AND v_why IS NULL);
    IF v_rows <> 0 OR v_open_count <> 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0201 proof/c: expired link must return 0 rows and not increment count, got rows=% open_count=% error=%',
        v_rows, v_open_count, v_why;
    END IF;

    RAISE NOTICE '0201 all proofs passed — rolling back fixture';
    RAISE EXCEPTION 'proof/0201/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0201/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  ASSERT (SELECT count(*) FROM guardops.account WHERE name = 'proof-0201') = 0,
    'fixture not cleaned up';
  RAISE NOTICE '0201 proof: nothing left behind';
END
$proof$;

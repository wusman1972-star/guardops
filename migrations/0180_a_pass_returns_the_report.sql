-- migrations/0180_a_pass_returns_the_report.sql
-- Board 12713. Two refusals block a valid pass from returning the report.
--
-- REFUSAL ONE  public.page_for_customer declared STABLE in 0179. PostgREST runs
--   STABLE functions in a read-only transaction; the pass branch UPDATEs
--   report_pass.used_at and raises. Fix: re-create the wrapper as VOLATILE.
--
-- REFUSAL TWO  page_lines calls act_as_house; act_as_house refuses any browser-
--   side caller (role=anon or authenticated) whose JWT subject does not match
--   the customer. A pass-only caller has no JWT subject, so the report is
--   refused with [NO HOUSE]. Fix: (a) add mint_house(p_account_id) so the HMAC
--   minting lives in one place; (b) re-create act_as_house to skip the browser-
--   identity check when the transaction already carries a valid minted house for
--   this account; (c) re-create page_for_customer to call mint_house after the
--   pass validates, so act_as_house short-circuits when page_lines calls it.

-- ── 1. mint_house ────────────────────────────────────────────────────────────
-- Extracted from act_as_house unchanged: same payload shape (account_id:
-- session_user:pg_current_xact_id), same HMAC over checker_key active, same
-- guardops.house value. The HMAC minting now lives in exactly one place.

CREATE OR REPLACE FUNCTION guardops.mint_house(p_account_id bigint)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $fn$
DECLARE
  v_secret  bytea;
  v_digest  text;
  v_payload text;
  v_sig     bytea;
  v_hex_sig text;
BEGIN
  SELECT ck.secret, ck.digest INTO v_secret, v_digest
    FROM guardops.checker_key ck WHERE ck.key_id = 'active';
  IF v_secret IS NULL THEN
    RAISE EXCEPTION '[NO HOUSE] no signing key installed';
  END IF;

  -- payload: account_id:session_user:transaction_id (same as original in 0100)
  -- binding the transaction id means a copy from another transaction will not verify
  v_payload := p_account_id::text
            || ':' || session_user
            || ':' || pg_catalog.pg_current_xact_id()::text;

  v_sig     := extensions.hmac(pg_catalog.convert_to(v_payload, 'UTF8'), v_secret, v_digest);
  v_hex_sig := pg_catalog.encode(v_sig, 'hex');

  PERFORM pg_catalog.set_config('guardops.house',
                                p_account_id::text || '.' || v_hex_sig,
                                true);
  RETURN p_account_id;
END
$fn$;

REVOKE EXECUTE ON FUNCTION guardops.mint_house(bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.mint_house(bigint) FROM anon;
REVOKE EXECUTE ON FUNCTION guardops.mint_house(bigint) FROM authenticated;
GRANT  EXECUTE ON FUNCTION guardops.mint_house(bigint) TO service_role;

-- ── 2. act_as_house (re-create) ──────────────────────────────────────────────
-- Keeps every existing check in the same order (0100).
-- New: before the browser-identity check, verify whether the current transaction
-- already carries a valid minted house for this account. If it does, return
-- early without the browser-identity check. A wrong, forged, or empty house
-- value cannot produce a matching HMAC and therefore does not skip anything.
-- Minting now delegates to mint_house; the HMAC computation is not duplicated.

CREATE OR REPLACE FUNCTION guardops.act_as_house(p_customer bigint)
  RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $fn$
DECLARE
  v_account_id    bigint;
  v_external      text;
  v_subject       text;
  v_claims        text;
  v_provider      text;
  v_browser       boolean := false;
  v_secret        bytea;
  v_digest        text;
  v_payload       text;
  v_sig           bytea;
  v_hex_sig       text;
  v_house         text;
  v_house_parts   text[];
  v_house_account bigint;
BEGIN
  SELECT c.account_id, c.external_id, c.provider
    INTO v_account_id, v_external, v_provider
    FROM guardops.customer c
   WHERE c.id = p_customer;
  IF NOT FOUND THEN
    RAISE EXCEPTION '[NO HOUSE] customer % does not exist', p_customer;
  END IF;

  IF NOT EXISTS (
    SELECT 1 FROM guardops.connected_account ca
     WHERE ca.customer_id = p_customer
       AND ca.status = 'ACTIVE'
  ) THEN
    RAISE EXCEPTION '[NO HOUSE] customer % has no ACTIVE sign-in', p_customer;
  END IF;

  -- Short-circuit: if the current transaction already carries a valid minted
  -- house for this account (e.g. set by page_for_customer's pass branch), skip
  -- the browser-identity check and return immediately. Verification recomputes
  -- the HMAC with the same payload. Without the signing-key secret a forged
  -- house value cannot produce a matching sig and falls through to the
  -- browser-identity check below.
  v_house := pg_catalog.current_setting('guardops.house', true);
  IF v_house IS NOT NULL AND v_house <> '' THEN
    v_house_parts := pg_catalog.string_to_array(v_house, '.');
    IF pg_catalog.array_length(v_house_parts, 1) = 2 THEN
      BEGIN
        v_house_account := v_house_parts[1]::bigint;
      EXCEPTION WHEN OTHERS THEN
        v_house_account := NULL;
      END;
      IF v_house_account IS NOT NULL AND v_house_account = v_account_id THEN
        SELECT ck.secret, ck.digest INTO v_secret, v_digest
          FROM guardops.checker_key ck WHERE ck.key_id = 'active';
        IF v_secret IS NOT NULL THEN
          v_payload := v_account_id::text
                    || ':' || session_user
                    || ':' || pg_catalog.pg_current_xact_id()::text;
          v_sig     := extensions.hmac(
                         pg_catalog.convert_to(v_payload, 'UTF8'),
                         v_secret, v_digest);
          v_hex_sig := pg_catalog.encode(v_sig, 'hex');
          IF v_hex_sig = v_house_parts[2] THEN
            RETURN v_account_id;
          END IF;
        END IF;
      END IF;
    END IF;
  END IF;

  -- Browser-identity check (unchanged from 0100). WHO IS BROWSER-SIDE IS
  -- DECIDED BY THE ROLE GUC, NOT BY THE PRESENCE OF A TOKEN. The role GUC is
  -- what SET ROLE writes; it is untouched by SECURITY DEFINER and PostgREST
  -- sets it from the token on every request.
  v_browser := pg_catalog.current_setting('role', true) IN ('authenticated', 'anon');

  IF v_browser THEN
    v_claims := pg_catalog.current_setting('request.jwt.claims', true);
    IF v_claims IS NOT NULL AND v_claims <> '' THEN
      BEGIN
        v_subject := (v_claims::jsonb) ->> 'sub';
      EXCEPTION WHEN OTHERS THEN
        v_subject := NULL;
      END;
    END IF;
    IF v_subject IS NULL OR v_subject = '' THEN
      v_subject := pg_catalog.current_setting('request.jwt.claim.sub', true);
    END IF;

    IF v_subject IS NULL OR v_subject = ''
       OR v_provider IS DISTINCT FROM 'supabase'
       OR v_external IS NULL OR v_external <> v_subject THEN
      RAISE EXCEPTION
        '[NO HOUSE] the signed-in person is not customer % - a caller may only act as themselves',
        p_customer;
    END IF;
  END IF;

  RETURN guardops.mint_house(v_account_id);
END
$fn$;

-- ── 3. guardops.page_for_customer (re-create) ────────────────────────────────
-- Pass branch: after the pass validates and the job-account match passes, calls
-- mint_house on the pass account so act_as_house short-circuits when page_lines
-- calls it. The signed-in branch is exactly as it was in 0179.

CREATE OR REPLACE FUNCTION guardops.page_for_customer(
  p_customer bigint,
  p_job_id   bigint,
  p_pass     text DEFAULT NULL
)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_cust_account bigint;
  v_job_account  bigint;
BEGIN
  IF p_pass IS NOT NULL THEN
    -- Pass path: validate the report pass for this exact customer.
    SELECT rp.account_id INTO v_cust_account
      FROM guardops.report_pass rp
     WHERE rp.pass        = p_pass
       AND rp.customer_id = p_customer
       AND clock_timestamp() < rp.expires_at;

    IF NOT FOUND THEN
      RAISE EXCEPTION
        '[PASS REFUSED] pass is invalid, expired, or not issued for customer %',
        p_customer;
    END IF;

    -- Record first use for audit.
    UPDATE guardops.report_pass
       SET used_at = clock_timestamp()
     WHERE pass = p_pass AND used_at IS NULL;

    SELECT j.account_id INTO v_job_account
      FROM guardops.job j
     WHERE j.id = p_job_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'job % not found', p_job_id;
    END IF;

    IF v_job_account IS DISTINCT FROM v_cust_account THEN
      RAISE EXCEPTION
        '[NOT YOURS] job % does not belong to customer %''s account',
        p_job_id, p_customer;
    END IF;

    -- Mint the house so act_as_house (called by page_lines) can short-circuit
    -- without a JWT. Without this call page_lines would see role=anon, no JWT
    -- subject, and refuse with [NO HOUSE].
    PERFORM guardops.mint_house(v_cust_account);

  ELSE
    -- Signed-in path: unchanged from 0179.
    PERFORM guardops.act_as_house(p_customer);

    SELECT c.account_id INTO v_cust_account
      FROM guardops.customer c
     WHERE c.id = p_customer;

    IF v_cust_account IS DISTINCT FROM guardops.current_account() THEN
      RAISE EXCEPTION
        '[NOT YOURS] customer % does not belong to the signed-in account',
        p_customer;
    END IF;

    SELECT j.account_id INTO v_job_account
      FROM guardops.job j
     WHERE j.id = p_job_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'job % not found', p_job_id;
    END IF;

    IF v_job_account IS DISTINCT FROM guardops.current_account() THEN
      RAISE EXCEPTION
        '[NOT YOURS] job % does not belong to the signed-in account',
        p_job_id;
    END IF;
  END IF;

  RETURN QUERY SELECT * FROM guardops.page_lines(p_customer, p_job_id);
END
$fn$;

-- ── 4. public.page_for_customer (re-create as VOLATILE) ──────────────────────
-- STABLE caused PostgREST to run this in a read-only transaction. The pass
-- branch UPDATEs report_pass.used_at and raised. VOLATILE permits the write.

CREATE OR REPLACE FUNCTION public.page_for_customer(
  p_customer bigint,
  p_job_id   bigint,
  p_pass     text DEFAULT NULL
)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE sql
VOLATILE
SET search_path TO ''
AS $$
  SELECT * FROM guardops.page_for_customer(p_customer, p_job_id, p_pass);
$$;

-- ── 5. Grants ────────────────────────────────────────────────────────────────
-- anon and authenticated reach guardops.page_for_customer through the public
-- wrapper. Both need USAGE on the guardops schema to resolve the function
-- reference, and EXECUTE to call it. The function is SECURITY DEFINER so all
-- sensitive reads and writes inside it run as postgres regardless of the caller.

GRANT USAGE  ON SCHEMA guardops TO anon, authenticated;
GRANT EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint, text) TO anon, authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ── 6. Proof ─────────────────────────────────────────────────────────────────
-- current_account() reads guardops.house (not a seat table). All fixture rows
-- carry account_id explicitly. The house is set by mint_house / act_as_house
-- before any call that internally reads current_account().
DO $proof$
DECLARE
  v_acct_id        bigint;
  v_cust_a         bigint;
  v_cust_b         bigint;
  v_job_a          bigint;
  v_pass_a         text;
  v_pass_expired   text;
  v_pass_b         text;
  v_rows           bigint;
  v_rows_own       bigint;
  v_refused        boolean;
  v_why            text;
  v_volatile       text;
  v_n              bigint;
BEGIN
  BEGIN
    -- ── fixture ────────────────────────────────────────────────────────────
    INSERT INTO guardops.account (name) VALUES ('proof-0180')
      RETURNING id INTO v_acct_id;

    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_acct_id, 'proof-0180-cust-a', 'supabase') RETURNING id INTO v_cust_a;
    INSERT INTO guardops.connected_account
      (account_id, customer_id, token_secret_name, status)
      VALUES (v_acct_id, v_cust_a, 'proof-0180-tok-a', 'ACTIVE');

    INSERT INTO guardops.customer (account_id, external_id, provider)
      VALUES (v_acct_id, 'proof-0180-cust-b', 'supabase') RETURNING id INTO v_cust_b;

    INSERT INTO guardops.job (what_for, account_id) VALUES ('proof-0180 job', v_acct_id)
      RETURNING id INTO v_job_a;

    v_pass_a := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');
    INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
      VALUES (v_cust_a, v_acct_id, v_pass_a, clock_timestamp() + interval '4 hours');

    v_pass_expired := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');
    INSERT INTO guardops.report_pass (customer_id, account_id, pass, issued_at, expires_at)
      VALUES (v_cust_a, v_acct_id, v_pass_expired,
              clock_timestamp() - interval '8 hours',
              clock_timestamp() - interval '4 hours');

    v_pass_b := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');
    INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
      VALUES (v_cust_b, v_acct_id, v_pass_b, clock_timestamp() + interval '4 hours');

    -- ── proof (a): anon, no JWT, valid pass → rows, no error ───────────────
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('request.jwt.claim.sub', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    SET LOCAL ROLE anon;
    BEGIN
      SELECT count(*) INTO v_rows
        FROM public.page_for_customer(v_cust_a, v_job_a, v_pass_a);
    EXCEPTION WHEN OTHERS THEN
      v_rows := -1; v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/a anon+pass: rows=% error=% pass=%',
      v_rows, v_why, (v_rows > 0 AND v_why IS NULL);
    IF v_rows <= 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0180 proof/a: expected >0 rows via valid pass, got rows=% error=%',
        v_rows, v_why;
    END IF;

    -- confirm row count equals what postgres gets via page_lines directly
    PERFORM guardops.act_as_house(v_cust_a);
    SELECT count(*) INTO v_rows_own FROM guardops.page_lines(v_cust_a, v_job_a);
    RAISE NOTICE 'proof/a row-match: via-pass=% via-page_lines=% pass=%',
      v_rows, v_rows_own, (v_rows = v_rows_own);
    IF v_rows <> v_rows_own THEN
      RAISE EXCEPTION '0180 proof/a: pass path returned % rows, page_lines returned %',
        v_rows, v_rows_own;
    END IF;

    -- ── proof (b): expired pass → [PASS REFUSED] ──────────────────────────
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_refused := false; v_why := NULL;
    BEGIN
      PERFORM * FROM public.page_for_customer(v_cust_a, v_job_a, v_pass_expired);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/b expired-pass: refused=% msg=% pass=%',
      v_refused, v_why, (v_refused AND v_why LIKE '%PASS REFUSED%');
    IF NOT v_refused OR v_why NOT LIKE '%PASS REFUSED%' THEN
      RAISE EXCEPTION '0180 proof/b expired: expected [PASS REFUSED], got: %',
        COALESCE(v_why, 'no exception');
    END IF;

    -- wrong-customer pass: B's pass presented as A
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_refused := false; v_why := NULL;
    BEGIN
      PERFORM * FROM public.page_for_customer(v_cust_a, v_job_a, v_pass_b);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/b wrong-cust: refused=% msg=% pass=%',
      v_refused, v_why, (v_refused AND v_why LIKE '%PASS REFUSED%');
    IF NOT v_refused OR v_why NOT LIKE '%PASS REFUSED%' THEN
      RAISE EXCEPTION '0180 proof/b wrong-cust: expected [PASS REFUSED], got: %',
        COALESCE(v_why, 'no exception');
    END IF;

    -- ── proof (c): hand-forged house value does not bypass act_as_house ────
    -- Forge v_acct_id with an all-zero sig. act_as_house recomputes the HMAC;
    -- sig mismatches; falls to browser-identity check; no JWT → [NO HOUSE].
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('request.jwt.claim.sub', '', true);
    PERFORM pg_catalog.set_config('guardops.house',
      v_acct_id::text || '.0000000000000000000000000000000000000000000000000000000000000000',
      true);
    SET LOCAL ROLE anon;
    v_refused := false; v_why := NULL;
    BEGIN
      PERFORM * FROM public.page_for_customer(v_cust_a, v_job_a);
    EXCEPTION WHEN OTHERS THEN
      v_refused := true; v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    RAISE NOTICE 'proof/c forged-house: refused=% msg=% pass=%',
      v_refused, v_why, (v_refused AND v_why LIKE '%NO HOUSE%');
    IF NOT v_refused OR v_why NOT LIKE '%NO HOUSE%' THEN
      RAISE EXCEPTION '0180 proof/c: forged house must refuse [NO HOUSE], got: %',
        COALESCE(v_why, 'no exception');
    END IF;

    -- ── proof (d): signed-in path unchanged ───────────────────────────────
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"proof-0180-cust-a","role":"authenticated"}', true);

    SET LOCAL ROLE authenticated;
    v_rows := 0; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows
        FROM public.page_for_customer(v_cust_a, v_job_a);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);

    RAISE NOTICE 'proof/d signed-in: rows=% error=% pass=%',
      v_rows, v_why, (v_rows > 0 AND v_why IS NULL);
    IF v_rows <= 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0180 proof/d: signed-in path must still work, got rows=% error=%',
        v_rows, v_why;
    END IF;

    -- ── proof (e): public wrapper is VOLATILE ─────────────────────────────
    SELECT p.provolatile::text INTO v_volatile
      FROM pg_catalog.pg_proc p
      JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
     WHERE n.nspname = 'public'
       AND p.proname = 'page_for_customer';

    RAISE NOTICE 'proof/e provolatile=% want=v pass=%', v_volatile, (v_volatile = 'v');
    IF v_volatile IS DISTINCT FROM 'v' THEN
      RAISE EXCEPTION '0180 proof/e: public.page_for_customer provolatile=% expected v',
        v_volatile;
    END IF;

    RAISE NOTICE '0180 all proofs passed — fixture rolled back, functions stand';
    RAISE EXCEPTION 'proof/0180/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0180/rollback' THEN
      NULL;
    ELSE
      RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name = 'proof-0180';
  ASSERT v_n = 0, 'nothing may be left after rollback, found ' || v_n;
  RAISE NOTICE 'proof/0180: nothing left behind';
END
$proof$;

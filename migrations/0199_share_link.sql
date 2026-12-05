-- migrations/0199_share_link.sql
-- Board 13002. A freelancer creates a share link; a client opens the report
-- with no login; the freelancer can kill the link without killing any other.
-- The code is 32 random bytes returned once as base64url. Only its sha256
-- is stored. share_open returns nothing for unknown, revoked, or expired
-- codes — the same empty result regardless of reason.

-- ── 1. table: report_share ───────────────────────────────────────────────────

CREATE TABLE guardops.report_share (
  id             bigserial    PRIMARY KEY,
  job_id         bigint       NOT NULL REFERENCES guardops.job(id),
  customer_id    bigint       NOT NULL REFERENCES guardops.customer(id),
  token_hash     text         NOT NULL UNIQUE,
  made_by        bigint       NOT NULL REFERENCES guardops.customer(id),
  made_at        timestamptz  NOT NULL DEFAULT now(),
  dies_at        timestamptz  NULL,
  revoked_at     timestamptz  NULL,
  last_opened_at timestamptz  NULL,
  open_count     integer      NOT NULL DEFAULT 0
);

REVOKE ALL ON guardops.report_share FROM PUBLIC;
REVOKE ALL ON TABLE guardops.report_share FROM anon, authenticated;
GRANT  ALL  ON TABLE guardops.report_share TO service_role;
GRANT  USAGE ON SEQUENCE guardops.report_share_id_seq TO service_role;

-- ── 2. guardops.share_make ───────────────────────────────────────────────────
-- Generates 32 random bytes, returns them as base64url exactly once, stores
-- only the sha256 of that string. Caller must own the job.

CREATE OR REPLACE FUNCTION guardops.share_make(
  p_job_id      bigint,
  p_customer_id bigint,
  p_dies_at     timestamptz DEFAULT NULL
)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_caller    bigint;
  v_job_acct  bigint;
  v_cust_acct bigint;
  v_raw_bytes bytea;
  v_code      text;
  v_hash      text;
BEGIN
  v_caller := guardops.caller_customer();
  IF v_caller IS NULL THEN
    RAISE EXCEPTION '[NOT YOURS] must be signed in to create a share link';
  END IF;

  SELECT j.account_id INTO v_job_acct
    FROM guardops.job j WHERE j.id = p_job_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'job % not found', p_job_id;
  END IF;

  SELECT c.account_id INTO v_cust_acct
    FROM guardops.customer c WHERE c.id = v_caller;

  IF v_cust_acct IS DISTINCT FROM v_job_acct THEN
    RAISE EXCEPTION '[NOT YOURS] job % does not belong to your account', p_job_id;
  END IF;

  v_raw_bytes := extensions.gen_random_bytes(32);
  -- base64 → base64url: + → -, / → _, strip newlines and padding
  v_code := replace(replace(
              translate(pg_catalog.encode(v_raw_bytes, 'base64'), '+/', '-_'),
              E'\n', ''), '=', '');
  -- store only sha256 of the code string, never the code itself
  v_hash := pg_catalog.encode(
              extensions.digest(pg_catalog.convert_to(v_code, 'UTF8'), 'sha256'),
              'hex');

  INSERT INTO guardops.report_share
    (job_id, customer_id, token_hash, made_by, dies_at)
  VALUES
    (p_job_id, p_customer_id, v_hash, v_caller, p_dies_at);

  RETURN v_code;
END
$fn$;

REVOKE EXECUTE ON FUNCTION guardops.share_make(bigint, bigint, timestamptz) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.share_make(bigint, bigint, timestamptz) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.share_make(bigint, bigint, timestamptz) TO authenticated, service_role;

-- ── 3. guardops.share_open ───────────────────────────────────────────────────
-- Hashes the code, finds a live row (not revoked, not past dies_at), stamps
-- last_opened_at and open_count, returns the same columns page_for_customer
-- returns. Returns nothing at all — no error — for bad, revoked, or dead codes.
-- SECURITY DEFINER so it can call mint_house without a JWT, matching the
-- pattern established by page_for_customer's pass branch (migration 0180).

CREATE OR REPLACE FUNCTION guardops.share_open(p_code text)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_hash        text;
  v_share_id    bigint;
  v_job_id      bigint;
  v_job_acct    bigint;
  v_customer_id bigint;
BEGIN
  IF p_code IS NULL OR pg_catalog.length(pg_catalog.btrim(p_code)) = 0 THEN
    RETURN;
  END IF;

  v_hash := pg_catalog.encode(
    extensions.digest(pg_catalog.convert_to(p_code, 'UTF8'), 'sha256'),
    'hex'
  );

  SELECT rs.id, rs.job_id INTO v_share_id, v_job_id
    FROM guardops.report_share rs
   WHERE rs.token_hash = v_hash
     AND rs.revoked_at IS NULL
     AND (rs.dies_at IS NULL OR rs.dies_at > clock_timestamp());

  IF NOT FOUND THEN
    RETURN; -- same empty result for wrong code, revoked, or expired
  END IF;

  UPDATE guardops.report_share
     SET last_opened_at = clock_timestamp(),
         open_count     = open_count + 1
   WHERE id = v_share_id;

  SELECT j.account_id INTO v_job_acct
    FROM guardops.job j WHERE j.id = v_job_id;

  SELECT c.id INTO v_customer_id
    FROM guardops.customer c
   WHERE c.account_id = v_job_acct
   ORDER BY c.id
   LIMIT 1;

  -- mint_house sets guardops.house so act_as_house (called inside page_lines)
  -- short-circuits without needing a JWT — same mechanism as the pass branch
  -- of page_for_customer (migration 0180).
  PERFORM guardops.mint_house(v_job_acct);

  RETURN QUERY SELECT * FROM guardops.page_lines(v_customer_id, v_job_id);
END
$fn$;

REVOKE EXECUTE ON FUNCTION guardops.share_open(text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.share_open(text) TO anon, authenticated, service_role;

-- ── 4. guardops.share_revoke ─────────────────────────────────────────────────
-- Sets revoked_at. Caller must own the job the share belongs to.

CREATE OR REPLACE FUNCTION guardops.share_revoke(p_id bigint)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_caller    bigint;
  v_job_id    bigint;
  v_job_acct  bigint;
  v_cust_acct bigint;
BEGIN
  v_caller := guardops.caller_customer();
  IF v_caller IS NULL THEN
    RAISE EXCEPTION '[NOT YOURS] must be signed in to revoke a share link';
  END IF;

  SELECT rs.job_id INTO v_job_id
    FROM guardops.report_share rs WHERE rs.id = p_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'share link % not found', p_id;
  END IF;

  SELECT j.account_id INTO v_job_acct
    FROM guardops.job j WHERE j.id = v_job_id;

  SELECT c.account_id INTO v_cust_acct
    FROM guardops.customer c WHERE c.id = v_caller;

  IF v_cust_acct IS DISTINCT FROM v_job_acct THEN
    RAISE EXCEPTION '[NOT YOURS] share link % does not belong to your account', p_id;
  END IF;

  UPDATE guardops.report_share
     SET revoked_at = clock_timestamp()
   WHERE id = p_id
     AND revoked_at IS NULL;
END
$fn$;

REVOKE EXECUTE ON FUNCTION guardops.share_revoke(bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.share_revoke(bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.share_revoke(bigint) TO authenticated, service_role;

-- ── 5. public wrappers ───────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.share_open(p_code text)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE sql
VOLATILE
SET search_path TO ''
AS $$
  SELECT * FROM guardops.share_open(p_code);
$$;

GRANT EXECUTE ON FUNCTION public.share_open(text) TO anon, authenticated, service_role;

CREATE OR REPLACE FUNCTION public.share_make(
  p_job_id      bigint,
  p_customer_id bigint,
  p_dies_at     timestamptz DEFAULT NULL
)
RETURNS text
LANGUAGE sql
VOLATILE
SET search_path TO ''
AS $$
  SELECT guardops.share_make(p_job_id, p_customer_id, p_dies_at);
$$;

REVOKE EXECUTE ON FUNCTION public.share_make(bigint, bigint, timestamptz) FROM anon;
GRANT  EXECUTE ON FUNCTION public.share_make(bigint, bigint, timestamptz) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.share_revoke(p_id bigint)
RETURNS void
LANGUAGE sql
VOLATILE
SET search_path TO ''
AS $$
  SELECT guardops.share_revoke(p_id);
$$;

REVOKE EXECUTE ON FUNCTION public.share_revoke(bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION public.share_revoke(bigint) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ── 6. Proof ─────────────────────────────────────────────────────────────────
-- All assertions run inside a subtransaction that is rolled back so no
-- fixture rows remain. The functions themselves are not rolled back.

DO $proof$
DECLARE
  v_acct_id    bigint;
  v_cust_id    bigint;
  v_job_id     bigint;
  v_auth_uid   uuid;
  v_code       text;
  v_hash       text;
  v_share_id   bigint;
  v_rows       bigint;
  v_rows_fake  bigint;
  v_rows_rev   bigint;
  v_why        text;
  v_open_count integer;
BEGIN
  BEGIN
    -- fixture: account, customer with known auth_user_id, active sign-in, job
    INSERT INTO guardops.account (name) VALUES ('proof-0199') RETURNING id INTO v_acct_id;

    v_auth_uid := extensions.gen_random_uuid();
    INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
      VALUES (v_acct_id, 'proof-0199-ext', 'supabase', v_auth_uid)
      RETURNING id INTO v_cust_id;

    INSERT INTO guardops.connected_account (account_id, customer_id, token_secret_name, status)
      VALUES (v_acct_id, v_cust_id, 'proof-0199-tok', 'ACTIVE');

    INSERT INTO guardops.job (what_for, account_id)
      VALUES ('proof-0199 job', v_acct_id)
      RETURNING id INTO v_job_id;

    -- ── proof (a): authenticated caller → share_make returns a code ──────────
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_code := NULL; v_why := NULL;
    BEGIN
      SELECT guardops.share_make(v_job_id, v_cust_id, NULL) INTO v_code;
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    RAISE NOTICE 'proof/a share_make: code_len=% error=% pass=%',
      pg_catalog.length(v_code), v_why, (v_code IS NOT NULL AND v_why IS NULL);
    IF v_code IS NULL OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0199 proof/a: share_make failed: %', coalesce(v_why, 'null code');
    END IF;

    -- ── proof (b): anon, no JWT, valid code → rows returned ──────────────────
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('request.jwt.claim.sub', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_rows := 0; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows FROM public.share_open(v_code);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/b share_open (valid, anon): rows=% error=% pass=%',
      v_rows, v_why, (v_rows > 0 AND v_why IS NULL);
    IF v_rows <= 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0199 proof/b: expected >0 rows via valid code, got rows=% error=%',
        v_rows, v_why;
    END IF;

    -- verify open_count incremented
    v_hash := pg_catalog.encode(
      extensions.digest(pg_catalog.convert_to(v_code, 'UTF8'), 'sha256'), 'hex');
    SELECT rs.id, rs.open_count INTO v_share_id, v_open_count
      FROM guardops.report_share rs WHERE rs.token_hash = v_hash;
    RAISE NOTICE 'proof/b open_count=% pass=%', v_open_count, (v_open_count = 1);
    IF v_open_count <> 1 THEN
      RAISE EXCEPTION '0199 proof/b: open_count must be 1, got %', v_open_count;
    END IF;

    -- ── proof (c): made-up code → empty result, no error ─────────────────────
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_rows_fake := -1; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows_fake FROM public.share_open('totally-fake-code-xxxxxxxx');
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/c fake code: rows=% error=% pass=%',
      v_rows_fake, v_why, (v_rows_fake = 0 AND v_why IS NULL);
    IF v_rows_fake <> 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0199 proof/c: fake code must return 0 rows with no error, got rows=% error=%',
        v_rows_fake, v_why;
    END IF;

    -- ── proof (d): revoke the link ────────────────────────────────────────────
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

    RAISE NOTICE 'proof/d revoke: error=% pass=%', v_why, (v_why IS NULL);
    IF v_why IS NOT NULL THEN
      RAISE EXCEPTION '0199 proof/d: revoke failed: %', v_why;
    END IF;

    -- verify revoked_at is set
    PERFORM 1 FROM guardops.report_share WHERE id = v_share_id AND revoked_at IS NOT NULL;
    IF NOT FOUND THEN
      RAISE EXCEPTION '0199 proof/d: revoked_at not set';
    END IF;

    -- ── proof (e): same code after revoke → empty result, no error ───────────
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_rows_rev := -1; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows_rev FROM public.share_open(v_code);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/e after-revoke: rows=% error=% pass=%',
      v_rows_rev, v_why, (v_rows_rev = 0 AND v_why IS NULL);
    IF v_rows_rev <> 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0199 proof/e: revoked link must return 0 rows, got rows=% error=%',
        v_rows_rev, v_why;
    END IF;

    -- ── proof (f): wrong-account caller refused on share_make ─────────────────
    DECLARE
      v_acct2  bigint;
      v_cust2  bigint;
      v_uid2   uuid;
      v_refused boolean;
    BEGIN
      INSERT INTO guardops.account (name) VALUES ('proof-0199-b') RETURNING id INTO v_acct2;
      v_uid2 := extensions.gen_random_uuid();
      INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
        VALUES (v_acct2, 'proof-0199-ext2', 'supabase', v_uid2)
        RETURNING id INTO v_cust2;
      -- other account tries to make a share for v_job_id (which belongs to v_acct_id)
      PERFORM pg_catalog.set_config('request.jwt.claims',
        '{"sub":"' || v_uid2::text || '","role":"authenticated"}', true);
      SET LOCAL ROLE authenticated;
      v_refused := false; v_why := NULL;
      BEGIN
        PERFORM guardops.share_make(v_job_id, v_cust2, NULL);
      EXCEPTION WHEN OTHERS THEN
        v_refused := true; v_why := SQLERRM;
      END;
      RESET ROLE;
      PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
      PERFORM pg_catalog.set_config('guardops.house', '', true);

      RAISE NOTICE 'proof/f wrong-account: refused=% msg=% pass=%',
        v_refused, v_why, (v_refused AND v_why LIKE '%NOT YOURS%');
      IF NOT v_refused OR v_why NOT LIKE '%NOT YOURS%' THEN
        RAISE EXCEPTION '0199 proof/f: wrong-account must be refused, got: %',
          coalesce(v_why, 'no exception');
      END IF;
    END;

    RAISE NOTICE '0199 all proofs passed — rolling back fixture';
    RAISE EXCEPTION 'proof/0199/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0199/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  -- nothing left behind
  ASSERT (SELECT count(*) FROM guardops.account WHERE name IN ('proof-0199','proof-0199-b')) = 0,
    'fixture not cleaned up';
  RAISE NOTICE '0199 proof: nothing left behind';
END
$proof$;

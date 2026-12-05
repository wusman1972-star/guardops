-- migrations/0200_share_list.sql
-- Board 13004. share_list so the owner can see which links are live
-- and select the right id to pass to share_revoke.

-- ── 1. guardops.share_list ───────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION guardops.share_list(p_job_id bigint)
RETURNS TABLE(
  id             bigint,
  made_at        timestamptz,
  dies_at        timestamptz,
  revoked_at     timestamptz,
  last_opened_at timestamptz,
  open_count     integer
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $fn$
DECLARE
  v_caller    bigint;
  v_job_acct  bigint;
  v_cust_acct bigint;
BEGIN
  v_caller := guardops.caller_customer();
  IF v_caller IS NULL THEN
    RAISE EXCEPTION '[NOT YOURS] must be signed in to list share links';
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

  RETURN QUERY
    SELECT rs.id, rs.made_at, rs.dies_at, rs.revoked_at, rs.last_opened_at, rs.open_count
      FROM guardops.report_share rs
     WHERE rs.job_id = p_job_id
     ORDER BY rs.made_at;
END
$fn$;

REVOKE EXECUTE ON FUNCTION guardops.share_list(bigint) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION guardops.share_list(bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION guardops.share_list(bigint) TO authenticated, service_role;

-- ── 2. public wrapper ────────────────────────────────────────────────────────

CREATE OR REPLACE FUNCTION public.share_list(p_job_id bigint)
RETURNS TABLE(
  id             bigint,
  made_at        timestamptz,
  dies_at        timestamptz,
  revoked_at     timestamptz,
  last_opened_at timestamptz,
  open_count     integer
)
LANGUAGE sql
VOLATILE
SET search_path TO ''
AS $$
  SELECT * FROM guardops.share_list(p_job_id);
$$;

REVOKE EXECUTE ON FUNCTION public.share_list(bigint) FROM anon;
GRANT  EXECUTE ON FUNCTION public.share_list(bigint) TO authenticated, service_role;

NOTIFY pgrst, 'reload schema';

-- ── 3. Proof ─────────────────────────────────────────────────────────────────

DO $proof$
DECLARE
  v_acct_id      bigint;
  v_cust_id      bigint;
  v_job_id       bigint;
  v_auth_uid     uuid;
  v_code1        text;
  v_code2        text;
  v_hash1        text;
  v_hash2        text;
  v_share_id1    bigint;
  v_share_id2    bigint;
  v_why          text;
  v_list_rows    bigint;
  v_rows_revoked bigint;
  v_rows_open    bigint;
  v_revoked_at   timestamptz;
BEGIN
  BEGIN
    INSERT INTO guardops.account (name) VALUES ('proof-0200') RETURNING id INTO v_acct_id;

    v_auth_uid := extensions.gen_random_uuid();
    INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
      VALUES (v_acct_id, 'proof-0200-ext', 'supabase', v_auth_uid)
      RETURNING id INTO v_cust_id;

    INSERT INTO guardops.connected_account (account_id, customer_id, token_secret_name, status)
      VALUES (v_acct_id, v_cust_id, 'proof-0200-tok', 'ACTIVE');

    INSERT INTO guardops.job (what_for, account_id)
      VALUES ('proof-0200 job', v_acct_id)
      RETURNING id INTO v_job_id;

    -- (a) make two links
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_why := NULL;
    BEGIN
      SELECT guardops.share_make(v_job_id, v_cust_id, NULL) INTO v_code1;
      SELECT guardops.share_make(v_job_id, v_cust_id, NULL) INTO v_code2;
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    RAISE NOTICE 'proof/a two links: code1_len=% code2_len=% error=% pass=%',
      pg_catalog.length(v_code1), pg_catalog.length(v_code2), v_why,
      (v_code1 IS NOT NULL AND v_code2 IS NOT NULL AND v_why IS NULL);
    IF v_code1 IS NULL OR v_code2 IS NULL OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0200 proof/a: share_make failed: %', coalesce(v_why, 'null code');
    END IF;

    v_hash1 := pg_catalog.encode(
      extensions.digest(pg_catalog.convert_to(v_code1, 'UTF8'), 'sha256'), 'hex');
    SELECT rs.id INTO v_share_id1
      FROM guardops.report_share rs WHERE rs.token_hash = v_hash1;

    v_hash2 := pg_catalog.encode(
      extensions.digest(pg_catalog.convert_to(v_code2, 'UTF8'), 'sha256'), 'hex');
    SELECT rs.id INTO v_share_id2
      FROM guardops.report_share rs WHERE rs.token_hash = v_hash2;

    -- (b) share_list returns 2 rows
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_list_rows := 0; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_list_rows FROM guardops.share_list(v_job_id);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    RAISE NOTICE 'proof/b share_list: rows=% error=% pass=%',
      v_list_rows, v_why, (v_list_rows = 2 AND v_why IS NULL);
    IF v_list_rows <> 2 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0200 proof/b: expected 2 rows from share_list, got rows=% error=%',
        v_list_rows, v_why;
    END IF;

    -- (c) revoke the first link
    PERFORM pg_catalog.set_config('request.jwt.claims',
      '{"sub":"' || v_auth_uid::text || '","role":"authenticated"}', true);
    SET LOCAL ROLE authenticated;
    v_why := NULL;
    BEGIN
      PERFORM guardops.share_revoke(v_share_id1);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;
    PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
    PERFORM pg_catalog.set_config('guardops.house', '', true);

    RAISE NOTICE 'proof/c revoke first (id=%): error=% pass=%',
      v_share_id1, v_why, (v_why IS NULL);
    IF v_why IS NOT NULL THEN
      RAISE EXCEPTION '0200 proof/c: revoke failed: %', v_why;
    END IF;

    -- (d) open both codes: revoked returns 0 rows; second returns without error
    PERFORM pg_catalog.set_config('guardops.house', '', true);
    SET LOCAL ROLE anon;
    v_rows_revoked := -1; v_rows_open := -1; v_why := NULL;
    BEGIN
      SELECT count(*) INTO v_rows_revoked FROM guardops.share_open(v_code1);
      SELECT count(*) INTO v_rows_open    FROM guardops.share_open(v_code2);
    EXCEPTION WHEN OTHERS THEN
      v_why := SQLERRM;
    END;
    RESET ROLE;

    RAISE NOTICE 'proof/d open after revoke: code1_rows=% code2_rows=% error=% pass=%',
      v_rows_revoked, v_rows_open, v_why,
      (v_rows_revoked = 0 AND v_rows_open >= 0 AND v_why IS NULL);
    IF v_rows_revoked <> 0 OR v_why IS NOT NULL THEN
      RAISE EXCEPTION '0200 proof/d: revoked code returned % rows (want 0), error=%',
        v_rows_revoked, v_why;
    END IF;

    -- (e) wrong-account caller on share_revoke → row unchanged
    DECLARE
      v_acct2   bigint;
      v_cust2   bigint;
      v_uid2    uuid;
      v_refused boolean;
    BEGIN
      INSERT INTO guardops.account (name) VALUES ('proof-0200-b') RETURNING id INTO v_acct2;
      v_uid2 := extensions.gen_random_uuid();
      INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
        VALUES (v_acct2, 'proof-0200-ext2', 'supabase', v_uid2)
        RETURNING id INTO v_cust2;

      PERFORM pg_catalog.set_config('request.jwt.claims',
        '{"sub":"' || v_uid2::text || '","role":"authenticated"}', true);
      SET LOCAL ROLE authenticated;
      v_refused := false; v_why := NULL;
      BEGIN
        PERFORM guardops.share_revoke(v_share_id2);
      EXCEPTION WHEN OTHERS THEN
        v_refused := true; v_why := SQLERRM;
      END;
      RESET ROLE;
      PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
      PERFORM pg_catalog.set_config('guardops.house', '', true);

      SELECT rs.revoked_at INTO v_revoked_at
        FROM guardops.report_share rs WHERE rs.id = v_share_id2;

      RAISE NOTICE 'proof/e wrong-account revoke: refused=% revoked_at=% pass=%',
        v_refused, v_revoked_at, (v_refused AND v_revoked_at IS NULL);
      IF NOT v_refused OR v_revoked_at IS NOT NULL THEN
        RAISE EXCEPTION '0200 proof/e: row must be unchanged, refused=% revoked_at=%',
          v_refused, v_revoked_at;
      END IF;
    END;

    -- (f) wrong-account caller refused on share_list
    DECLARE
      v_acct3   bigint;
      v_cust3   bigint;
      v_uid3    uuid;
      v_refused boolean;
    BEGIN
      INSERT INTO guardops.account (name) VALUES ('proof-0200-c') RETURNING id INTO v_acct3;
      v_uid3 := extensions.gen_random_uuid();
      INSERT INTO guardops.customer (account_id, external_id, provider, auth_user_id)
        VALUES (v_acct3, 'proof-0200-ext3', 'supabase', v_uid3)
        RETURNING id INTO v_cust3;

      PERFORM pg_catalog.set_config('request.jwt.claims',
        '{"sub":"' || v_uid3::text || '","role":"authenticated"}', true);
      SET LOCAL ROLE authenticated;
      v_refused := false; v_why := NULL;
      BEGIN
        PERFORM guardops.share_list(v_job_id);
      EXCEPTION WHEN OTHERS THEN
        v_refused := true; v_why := SQLERRM;
      END;
      RESET ROLE;
      PERFORM pg_catalog.set_config('request.jwt.claims', '', true);
      PERFORM pg_catalog.set_config('guardops.house', '', true);

      RAISE NOTICE 'proof/f wrong-account share_list: refused=% msg=% pass=%',
        v_refused, v_why, (v_refused AND v_why LIKE '%NOT YOURS%');
      IF NOT v_refused OR v_why NOT LIKE '%NOT YOURS%' THEN
        RAISE EXCEPTION '0200 proof/f: wrong-account must be refused on share_list, got: %',
          coalesce(v_why, 'no exception');
      END IF;
    END;

    RAISE NOTICE '0200 all proofs passed — rolling back fixture';
    RAISE EXCEPTION 'proof/0200/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0200/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  ASSERT (SELECT count(*) FROM guardops.account
           WHERE name IN ('proof-0200','proof-0200-b','proof-0200-c')) = 0,
    'fixture not cleaned up';
  RAISE NOTICE '0200 proof: nothing left behind';
END
$proof$;

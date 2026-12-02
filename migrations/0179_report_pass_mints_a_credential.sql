-- Board 12710: site_handoff_take mints a report pass; page_for_customer accepts it.
-- Lifetime: 4 hours. Long enough to read without being interrupted; short enough
-- that a copied value is worth little.

-- ── 1. Table ────────────────────────────────────────────────────────────────

CREATE TABLE guardops.report_pass (
  id          bigint      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
  customer_id bigint      NOT NULL REFERENCES guardops.customer(id),
  account_id  bigint      NOT NULL,
  pass        text        NOT NULL CHECK (length(pass) >= 32),
  issued_at   timestamptz NOT NULL DEFAULT clock_timestamp(),
  expires_at  timestamptz NOT NULL,
  used_at     timestamptz
);

-- ── 2. INSERT guard ─────────────────────────────────────────────────────────
-- RLS on with no INSERT policy means no non-superuser role may INSERT directly.
-- The SECURITY DEFINER functions below run as postgres (superuser) and bypass RLS.

ALTER TABLE guardops.report_pass ENABLE ROW LEVEL SECURITY;

-- ── 3. Drop old two-argument overloads before replacing with three-argument ──
-- (PostgreSQL would leave both alive and make calls with 2 args ambiguous.)

DROP FUNCTION IF EXISTS guardops.page_for_customer(bigint, bigint);
DROP FUNCTION IF EXISTS public.page_for_customer(bigint, bigint);

-- ── 4. site_handoff_take – mint and return the pass ─────────────────────────

CREATE OR REPLACE FUNCTION guardops.site_handoff_take(p_code_hash text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_hand record;
  v_cust bigint;
  v_acct bigint;
  v_pass text;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;

  SELECT id, used_at, expires_at, connected_account_id
    INTO v_hand
    FROM guardops.site_handoff
   WHERE code_hash = p_code_hash
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such code');
  END IF;

  IF v_hand.used_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'already used');
  END IF;

  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

  SELECT ca.customer_id, ca.account_id
    INTO v_cust, v_acct
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');

  INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
  VALUES (v_cust, v_acct, v_pass, clock_timestamp() + interval '4 hours');

  RETURN jsonb_build_object(
    'ok',          true,
    'customer_id', v_cust,
    'account_id',  v_acct,
    'pass',        v_pass
  );
END;
$$;

-- ── 5. page_for_customer – accept pass as an optional credential ─────────────

CREATE OR REPLACE FUNCTION guardops.page_for_customer(
  p_customer bigint,
  p_job_id   bigint,
  p_pass     text DEFAULT NULL
)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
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

  ELSE
    -- Existing credential path (unchanged).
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
END;
$$;

-- ── 6. Public wrapper – pass through the new parameter ──────────────────────

CREATE OR REPLACE FUNCTION public.page_for_customer(
  p_customer bigint,
  p_job_id   bigint,
  p_pass     text DEFAULT NULL
)
RETURNS TABLE(line_no integer, heading text, body text, proof text, detail text)
LANGUAGE sql
STABLE
SET search_path TO ''
AS $$
  SELECT * FROM guardops.page_for_customer(p_customer, p_job_id, p_pass);
$$;

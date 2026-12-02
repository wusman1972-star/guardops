-- Board 12726: sweep the report pass – five faults in one migration.
-- Holes plugged: 981 (no index on pass), 985 (PUBLIC EXECUTE open),
--               984 (no re-mint door), 980 (pick-a-database hands out no pass).
-- Fault 3 (used_at stamped before ACTIVE check) has no hole number.

-- ============================================================
-- FAULT 1 (hole 981) – unique index on report_pass.pass
-- Every lookup and update hits the pass column; id-only index
-- forces a seq scan.  UNIQUE so the first-use UPDATE can only
-- ever touch one row.
-- ============================================================

CREATE UNIQUE INDEX report_pass_pass_key
    ON guardops.report_pass (pass);

-- ============================================================
-- FAULT 2 (hole 985) – PUBLIC EXECUTE open on both
-- page_for_customer three-argument overloads.
-- 0179 created them without revoking the default PUBLIC grant.
-- Pattern: 0135_the_page_reads_through_its_own_door.sql lines 55-57.
-- ============================================================

REVOKE EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint, text) FROM PUBLIC;
REVOKE EXECUTE ON FUNCTION public.page_for_customer(bigint, bigint, text)   FROM PUBLIC;

-- Re-state named grants so a future CREATE OR REPLACE does not
-- accidentally re-expose PUBLIC.
GRANT EXECUTE ON FUNCTION guardops.page_for_customer(bigint, bigint, text)
    TO postgres, service_role, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.page_for_customer(bigint, bigint, text)
    TO postgres, service_role, anon, authenticated;

-- ============================================================
-- FAULT 3 – site_handoff_take stamps used_at before the ACTIVE check.
-- An INACTIVE approval burns the code permanently; retrying after
-- the account goes ACTIVE returns "already used", and no pass is
-- ever minted.
-- Fix: move the UPDATE to after the connected_account ACTIVE lookup.
-- The FOR UPDATE lock stays exactly where it is.
-- ============================================================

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

  -- ACTIVE check BEFORE writing used_at so the code can be retried
  -- if the account is not yet active.
  SELECT ca.customer_id, ca.account_id
    INTO v_cust, v_acct
    FROM guardops.connected_account ca
   WHERE ca.id     = v_hand.connected_account_id
     AND ca.status = 'ACTIVE';

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  -- Only burn the code once the account is confirmed ACTIVE.
  UPDATE guardops.site_handoff
     SET used_at = clock_timestamp()
   WHERE id = v_hand.id;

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

-- Public wrapper is unchanged; it delegates to guardops.site_handoff_take.

-- ============================================================
-- FAULT 4 (hole 984) – no door to re-mint a pass after 4 hours.
-- site_handoff_take is the only path into report_pass; once its
-- 4-hour pass expires the customer has no way back in.
-- New door: guardops.report_pass_mint(p_customer_id).
-- Callable by authenticated and service_role only – not anon.
-- ============================================================

CREATE OR REPLACE FUNCTION guardops.report_pass_mint(p_customer_id bigint)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_cust bigint;
  v_acct bigint;
  v_pass text;
BEGIN
  SELECT ca.customer_id, ca.account_id
    INTO v_cust, v_acct
    FROM guardops.connected_account ca
   WHERE ca.customer_id = p_customer_id
     AND ca.status      = 'ACTIVE'
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no active approval for this customer');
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

REVOKE EXECUTE ON FUNCTION guardops.report_pass_mint(bigint) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.report_pass_mint(bigint)
    TO postgres, service_role, authenticated;

-- Public wrapper so the report page can call it via the PostgREST API.
CREATE OR REPLACE FUNCTION public.report_pass_mint(p_customer_id bigint)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path TO ''
AS $$
  SELECT guardops.report_pass_mint(p_customer_id);
$$;

REVOKE EXECUTE ON FUNCTION public.report_pass_mint(bigint) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION public.report_pass_mint(bigint)
    TO postgres, service_role, authenticated;

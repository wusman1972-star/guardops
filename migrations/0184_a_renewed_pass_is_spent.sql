-- Board 12739: two faults in report_pass_renew.
-- Fault 1: timing arithmetic cannot prove a pass was spent; stamp renewed_at instead.
-- Fault 2: ACTIVE check matched any account the customer holds, not the pass own account.

-- ============================================================
-- STEP 1 -- add renewed_at to record when a pass was consumed by renewal.
-- ============================================================

ALTER TABLE guardops.report_pass ADD COLUMN renewed_at timestamptz;

-- ============================================================
-- STEP 2 -- replace report_pass_renew with the fixed body.
-- Changes only:
--   * expires_at vs issued_at timing guard removed; replaced by renewed_at IS NOT NULL
--   * kill UPDATE also sets renewed_at = clock_timestamp()
--   * ACTIVE check now also requires ca.account_id = v_row.account_id
-- Everything else preserved: FOR UPDATE, 30-day chain_started_at limit,
-- kill-old-pass, 24 bytes hex, 4-hour window, same signature, same grants.
-- ============================================================

CREATE OR REPLACE FUNCTION guardops.report_pass_renew(p_old_pass text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_row  guardops.report_pass%ROWTYPE;
  v_pass text;
BEGIN
  SELECT * INTO v_row
    FROM guardops.report_pass
   WHERE pass = p_old_pass
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such pass');
  END IF;

  IF v_row.renewed_at IS NOT NULL THEN
    RETURN jsonb_build_object('ok', false, 'why', 'pass already renewed');
  END IF;

  -- Hard outer limit: 30 days from the start of the original chain.
  IF clock_timestamp() >= v_row.chain_started_at + interval '30 days' THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too old to renew');
  END IF;

  -- Connected account for the pass own account must still be ACTIVE.
  PERFORM 1
    FROM guardops.connected_account ca
   WHERE ca.customer_id = v_row.customer_id
     AND ca.account_id  = v_row.account_id
     AND ca.status      = 'ACTIVE'
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  -- Kill the old pass: expire immediately, stamp first use, record renewal.
  UPDATE guardops.report_pass
     SET expires_at  = clock_timestamp(),
         used_at     = coalesce(used_at, clock_timestamp()),
         renewed_at  = clock_timestamp()
   WHERE pass = p_old_pass;

  -- Mint a fresh pass for the same customer and account.
  v_pass := pg_catalog.encode(extensions.gen_random_bytes(24), 'hex');

  INSERT INTO guardops.report_pass
         (customer_id, account_id, pass, expires_at, chain_started_at)
  VALUES (v_row.customer_id, v_row.account_id, v_pass,
          clock_timestamp() + interval '4 hours',
          v_row.chain_started_at);

  RETURN jsonb_build_object(
    'ok',          true,
    'customer_id', v_row.customer_id,
    'account_id',  v_row.account_id,
    'pass',        v_pass
  );
END;
$$;

REVOKE EXECUTE ON FUNCTION guardops.report_pass_renew(text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION guardops.report_pass_renew(text)
    TO postgres, service_role, authenticated;

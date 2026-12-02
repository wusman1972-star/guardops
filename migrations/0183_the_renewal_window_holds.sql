-- Board 12737: two faults in the renewal window.
-- Fault 1: expires_at check refused the expired pass renewal exists to serve.
-- Fault 2: 30-day cap read issued_at off the renewed row, resetting on each renewal.

-- ============================================================
-- STEP 1 -- add chain_started_at to track the original chain start.
-- DEFAULT clock_timestamp() covers new passes from site_handoff_take.
-- Backfill sets existing rows to their issued_at.
-- ============================================================

ALTER TABLE guardops.report_pass
  ADD COLUMN chain_started_at timestamptz NOT NULL DEFAULT clock_timestamp();

UPDATE guardops.report_pass
   SET chain_started_at = issued_at;

-- ============================================================
-- STEP 2 -- replace report_pass_renew with the fixed body.
-- Changes only:
--   * expires_at refusal replaced: a naturally-expired pass has
--     expires_at = issued_at + 4h (± microseconds); a killed pass has
--     expires_at = clock_timestamp() which is > issued_at + 4h 30s.
--     The check refuses the killed pass without touching a natural expiry.
--   * 30-day check reads chain_started_at instead of issued_at
--   * INSERT carries chain_started_at from the old row into the new one
-- Everything else preserved: FOR UPDATE, ACTIVE check, kill-old-pass,
-- 24 bytes hex, 4-hour window, same signature, same grants.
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

  -- A killed pass has expires_at set to clock_timestamp() at kill time, which is
  -- past issued_at + 4 hours (renewal always happens after natural expiry).
  -- A naturally expired pass has expires_at = issued_at + 4 hours exactly.
  -- 30-second tolerance covers microsecond drift in the original INSERT.
  IF v_row.expires_at > v_row.issued_at + interval '4 hours 30 seconds' THEN
    RETURN jsonb_build_object('ok', false, 'why', 'pass already renewed');
  END IF;

  -- Hard outer limit: 30 days from the start of the original chain.
  IF clock_timestamp() >= v_row.chain_started_at + interval '30 days' THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too old to renew');
  END IF;

  -- Connected account must still be ACTIVE.
  PERFORM 1
    FROM guardops.connected_account ca
   WHERE ca.customer_id = v_row.customer_id
     AND ca.status      = 'ACTIVE'
   LIMIT 1;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'approval not active');
  END IF;

  -- Kill the old pass: expire immediately, stamp first use.
  UPDATE guardops.report_pass
     SET expires_at = clock_timestamp(),
         used_at    = coalesce(used_at, clock_timestamp())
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

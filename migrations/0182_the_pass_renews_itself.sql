-- Board 12735: drop report_pass_mint, replace with report_pass_renew.
-- Hole 989: public.report_pass_mint held EXECUTE for anon, letting a stranger
-- mint a valid 4-hour pass for any customer just by supplying their id.
-- Fix: refresh-token rotation -- the old pass is the credential, no customer id.

-- ============================================================
-- STEP 1 -- drop the mint functions that accept a customer id.
-- Both created by 0181.  Caller loses the ability to open by id.
-- ============================================================

DROP FUNCTION IF EXISTS public.report_pass_mint(bigint);
DROP FUNCTION IF EXISTS guardops.report_pass_mint(bigint);

-- ============================================================
-- STEP 2 -- guardops.report_pass_renew: rotate the pass.
-- Old pass is the credential; no customer id argument.
-- ============================================================

CREATE FUNCTION guardops.report_pass_renew(p_old_pass text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_row  guardops.report_pass%ROWTYPE;
  v_pass text;
BEGIN
  -- Lock the row first so concurrent renews cannot both win.
  SELECT * INTO v_row
    FROM guardops.report_pass
   WHERE pass = p_old_pass
   FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('ok', false, 'why', 'no such pass');
  END IF;

  -- Reject a pass that has already been killed (renewed or naturally elapsed).
  IF clock_timestamp() >= v_row.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'pass already expired');
  END IF;

  -- Hard outer limit: 30 days from issuance.
  IF clock_timestamp() >= v_row.issued_at + interval '30 days' THEN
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

  INSERT INTO guardops.report_pass (customer_id, account_id, pass, expires_at)
  VALUES (v_row.customer_id, v_row.account_id, v_pass,
          clock_timestamp() + interval '4 hours');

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

-- ============================================================
-- STEP 3 -- public.report_pass_renew: one-line wrapper.
-- anon is correct: readout page has no sign-in; old pass is the credential.
-- ============================================================

CREATE FUNCTION public.report_pass_renew(p_old_pass text)
RETURNS jsonb
LANGUAGE sql
SECURITY DEFINER
SET search_path TO ''
AS $$
  SELECT guardops.report_pass_renew(p_old_pass);
$$;

REVOKE EXECUTE ON FUNCTION public.report_pass_renew(text) FROM PUBLIC;
GRANT  EXECUTE ON FUNCTION public.report_pass_renew(text)
    TO postgres, service_role, authenticated, anon;

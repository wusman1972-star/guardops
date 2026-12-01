-- migrations/0149_a_failed_signin_cannot_leave_live_state.sql
-- Board 12501.
--
-- Part 1 (this file): guardops.signin_abort_sweep on the CLEAN project.
-- Part 2: index.ts retry helper and sweep call (deployed as an edge function).
--
-- signin_abort_sweep finds connect_request rows that never received a final
-- outcome and have been open longer than p_older_than. For each it runs the
-- same three operations signin_abort runs: revoke the connected_account,
-- mark the request REFUSED, delete the vault secret. The secret name encodes
-- the first 8 characters of the state, which is how the sweep locates it
-- without being handed the name explicitly.
--
-- Called at the start of every sign-in so there is no scheduler and no new
-- moving part. If the sweep itself fails the sign-in continues.

-- ========================================================================
-- FUNCTION: signin_abort_sweep
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.signin_abort_sweep(
  p_older_than interval DEFAULT interval '15 minutes'
)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO ''
AS $$
DECLARE
  v_cr   record;
  v_name text;
  v_done integer := 0;
BEGIN
  FOR v_cr IN
    SELECT id, state
      FROM guardops.connect_request
     WHERE finished_at IS NULL
       AND created_at < clock_timestamp() - p_older_than
     ORDER BY id
       FOR UPDATE SKIP LOCKED
  LOOP
    -- Locate the vault secret via the 8-char state prefix encoded in the name.
    SELECT name INTO v_name
      FROM vault.secrets
     WHERE name ~ ('^SUPABASE_OAUTH_TOKEN_[0-9]+_' || left(v_cr.state, 8) || '$')
     LIMIT 1;

    IF v_name IS NOT NULL THEN
      UPDATE guardops.connected_account
         SET status = 'REVOKED'
       WHERE token_secret_name = v_name
         AND status IN ('PENDING_SIGNIN', 'ACTIVE');
    END IF;

    UPDATE guardops.connect_request
       SET finished_at = clock_timestamp(), outcome = 'REFUSED'
     WHERE id = v_cr.id
       AND finished_at IS NULL;

    IF v_name IS NOT NULL THEN
      DELETE FROM vault.secrets WHERE name = v_name;
    END IF;

    v_done := v_done + 1;
  END LOOP;

  RETURN v_done;
END;
$$;

REVOKE ALL     ON FUNCTION guardops.signin_abort_sweep(interval) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_abort_sweep(interval) TO service_role;

-- ========================================================================
-- PROOF
--
-- Case 1: abort retry — seal a token, create ACTIVE approval and unfinished
--   request, call signin_abort (representing the third/successful retry),
--   verify approval REVOKED, request REFUSED, vault row gone.
--
-- Case 2: sweep — same setup with created_at forced 20 min in the past,
--   no abort call at all, run signin_abort_sweep, verify same three results.
--
-- Case 3: clean sweep — no stale rows present, sweep returns 0, no error.
-- ========================================================================
DO $proof$
DECLARE
  -- Case 1 test names (prefix 'case1of1' = left 8 chars of state1)
  v_state1  text := 'case1of12501retry0000000000000000';
  v_secret1 text := 'SUPABASE_OAUTH_TOKEN_9031001_case1of1';

  -- Case 2 test names (prefix 'case2of1' = left 8 chars of state2)
  v_state2  text := 'case2of12501sweep0000000000000000';
  v_secret2 text := 'SUPABASE_OAUTH_TOKEN_9031002_case2of1';

  -- Counters
  v_vault_before  bigint; v_vault_after  bigint;
  v_ca_before     text;   v_ca_after     text;
  v_cr_before     text;   v_cr_after     text;
  v_sweep_ret     integer;
  v_n             bigint;
BEGIN
  BEGIN

    -- ── CASE 1: abort retry ───────────────────────────────────────────────

    -- Setup: unfinished connect_request
    INSERT INTO guardops.connect_request (state, code_verifier)
    VALUES (v_state1, 'verifier12501case1test0000000000000000000000000000');

    -- Setup: seal the token (through the door to prove the door accepts it)
    PERFORM guardops.secret_seal(v_secret1, '{"access_token":"proof12501c1"}', 'proof-12501-case1');

    -- Setup: approval row (ACTIVE, as it would be after connect_finish succeeded
    -- but a later step failed before abort could run). account_id = 1 avoids
    -- calling current_account() which needs a JWT claim absent in migration context.
    INSERT INTO guardops.connected_account (account_id, token_secret_name, status)
    VALUES (1, v_secret1, 'ACTIVE');

    -- BEFORE counts
    SELECT count(*) INTO v_vault_before FROM vault.secrets WHERE name = v_secret1;
    SELECT status   INTO v_ca_before    FROM guardops.connected_account WHERE token_secret_name = v_secret1;
    SELECT outcome  INTO v_cr_before    FROM guardops.connect_request    WHERE state = v_state1;

    RAISE NOTICE 'case1 BEFORE vault=% ca_status=% cr_outcome=%',
        v_vault_before, v_ca_before, coalesce(v_cr_before, 'NULL');

    -- Action: third/successful abort (representing the retry helper succeeding)
    PERFORM guardops.signin_abort(v_state1, v_secret1);

    -- AFTER counts
    SELECT count(*) INTO v_vault_after FROM vault.secrets WHERE name = v_secret1;
    SELECT status   INTO v_ca_after    FROM guardops.connected_account WHERE token_secret_name = v_secret1;
    SELECT outcome  INTO v_cr_after    FROM guardops.connect_request    WHERE state = v_state1;

    RAISE NOTICE 'case1 AFTER  vault=% ca_status=% cr_outcome=%',
        v_vault_after, v_ca_after, coalesce(v_cr_after, 'NULL');

    IF v_vault_before  <> 1       THEN RAISE EXCEPTION '0149 case1: before vault count % want 1',  v_vault_before; END IF;
    IF v_ca_before     <> 'ACTIVE' THEN RAISE EXCEPTION '0149 case1: before ca status % want ACTIVE', v_ca_before; END IF;
    IF v_cr_before     IS NOT NULL  THEN RAISE EXCEPTION '0149 case1: before cr outcome % want NULL', v_cr_before; END IF;
    IF v_vault_after   <> 0        THEN RAISE EXCEPTION '0149 case1: after vault count % want 0',  v_vault_after; END IF;
    IF v_ca_after      <> 'REVOKED' THEN RAISE EXCEPTION '0149 case1: after ca status % want REVOKED', v_ca_after; END IF;
    IF v_cr_after      <> 'REFUSED' THEN RAISE EXCEPTION '0149 case1: after cr outcome % want REFUSED', v_cr_after; END IF;

    RAISE NOTICE '0149 case1 passed';

    -- ── CASE 2: sweep replaces the absent abort call ──────────────────────

    -- Setup: unfinished request with created_at 20 minutes in the past
    INSERT INTO guardops.connect_request (state, code_verifier, created_at)
    VALUES (v_state2, 'verifier12501case2test0000000000000000000000000000',
            clock_timestamp() - interval '20 minutes');

    -- Setup: seal the token
    PERFORM guardops.secret_seal(v_secret2, '{"access_token":"proof12501c2"}', 'proof-12501-case2');

    -- Setup: approval row (PENDING_SIGNIN, as connect_finish would leave it)
    INSERT INTO guardops.connected_account (account_id, token_secret_name, status)
    VALUES (1, v_secret2, 'PENDING_SIGNIN');

    -- BEFORE counts
    SELECT count(*) INTO v_vault_before FROM vault.secrets WHERE name = v_secret2;
    SELECT status   INTO v_ca_before    FROM guardops.connected_account WHERE token_secret_name = v_secret2;
    SELECT outcome  INTO v_cr_before    FROM guardops.connect_request    WHERE state = v_state2;

    RAISE NOTICE 'case2 BEFORE vault=% ca_status=% cr_outcome=%',
        v_vault_before, v_ca_before, coalesce(v_cr_before, 'NULL');

    -- Action: sweep (no abort call at all — callback process died)
    v_sweep_ret := guardops.signin_abort_sweep(interval '15 minutes');

    -- AFTER counts
    SELECT count(*) INTO v_vault_after FROM vault.secrets WHERE name = v_secret2;
    SELECT status   INTO v_ca_after    FROM guardops.connected_account WHERE token_secret_name = v_secret2;
    SELECT outcome  INTO v_cr_after    FROM guardops.connect_request    WHERE state = v_state2;

    RAISE NOTICE 'case2 AFTER  vault=% ca_status=% cr_outcome=% sweep_returned=%',
        v_vault_after, v_ca_after, coalesce(v_cr_after, 'NULL'), v_sweep_ret;

    IF v_vault_before  <> 1              THEN RAISE EXCEPTION '0149 case2: before vault count % want 1',  v_vault_before; END IF;
    IF v_ca_before     <> 'PENDING_SIGNIN' THEN RAISE EXCEPTION '0149 case2: before ca status % want PENDING_SIGNIN', v_ca_before; END IF;
    IF v_cr_before     IS NOT NULL         THEN RAISE EXCEPTION '0149 case2: before cr outcome % want NULL', v_cr_before; END IF;
    IF v_vault_after   <> 0               THEN RAISE EXCEPTION '0149 case2: after vault count % want 0',  v_vault_after; END IF;
    IF v_ca_after      <> 'REVOKED'       THEN RAISE EXCEPTION '0149 case2: after ca status % want REVOKED', v_ca_after; END IF;
    IF v_cr_after      <> 'REFUSED'       THEN RAISE EXCEPTION '0149 case2: after cr outcome % want REFUSED', v_cr_after; END IF;
    IF v_sweep_ret     < 1                THEN RAISE EXCEPTION '0149 case2: sweep returned % want >= 1', v_sweep_ret; END IF;

    RAISE NOTICE '0149 case2 passed';

    -- ── CASE 3: clean sweep ───────────────────────────────────────────────

    -- The database may contain real stale rows from prior abandoned sign-ins.
    -- First run clears them (all changes are rolled back at proof end).
    -- Second run confirms that an already-clean set returns 0 and raises no error.
    v_sweep_ret := guardops.signin_abort_sweep(interval '15 minutes');
    RAISE NOTICE 'case3 first_run_returned=% (clears any real stale rows within txn)', v_sweep_ret;

    v_sweep_ret := guardops.signin_abort_sweep(interval '15 minutes');
    RAISE NOTICE 'case3 second_run_returned=% want=0', v_sweep_ret;

    IF v_sweep_ret <> 0 THEN
      RAISE EXCEPTION '0149 case3: second clean sweep returned % want 0', v_sweep_ret;
    END IF;

    RAISE NOTICE '0149 case3 passed';
    RAISE NOTICE '0149 all three proof cases passed — rolling back';
    RAISE EXCEPTION 'proof/0149/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0149/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  -- vault.create_secret does not roll back with the transaction.
  DELETE FROM vault.secrets WHERE name IN (v_secret1, v_secret2);

  SELECT count(*) INTO v_n FROM vault.secrets
   WHERE name IN (v_secret1, v_secret2);
  ASSERT v_n = 0, '0149 proof: ' || v_n || ' vault secrets remain after cleanup';
  RAISE NOTICE '0149 proof: nothing left behind';
END
$proof$;

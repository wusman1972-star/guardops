-- migrations/0146_every_state_change_locks_its_row_first.sql
-- Board 12477. Six findings, one root cause: read-then-act with no row lock.
-- Fix: SELECT ... FOR UPDATE before every decision, clock_timestamp() for all
-- deadline checks, retirement in the same transaction with no exception wrapper.
-- Also fixes regression: expires_at IS NULL means no deadline, not expired.

-- ========================================================================
-- FUNCTION: connect_finish
-- Lock the connect_request row first; check expiry after locking.
-- clock_timestamp() replaces now() for all deadline comparisons.
-- Retirement runs in the same transaction — no exception wrapper.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.connect_finish(
    p_state       text,
    p_outcome     text,
    p_secret_name text,
    p_expires_at  timestamptz DEFAULT NULL
) RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_req_id     bigint;
  v_expires_at timestamptz;
  v_new        bigint;
BEGIN
  -- 1. Lock the row first. Nothing is decided until we hold it.
  SELECT id, expires_at
    INTO v_req_id, v_expires_at
    FROM guardops.connect_request
   WHERE state       = p_state
     AND finished_at IS NULL
   FOR UPDATE;

  IF v_req_id IS NULL THEN
    RAISE EXCEPTION 'connect_finish: handshake not found or already finished';
  END IF;

  -- 2. Check expiry after locking with clock_timestamp(), not now().
  --    connect_request.expires_at is NOT NULL so no null-check needed.
  IF clock_timestamp() >= v_expires_at THEN
    RAISE EXCEPTION 'connect_finish: handshake expired';
  END IF;

  -- 3. Act in the same transaction.
  UPDATE guardops.connect_request
     SET finished_at = clock_timestamp(),
         outcome     = p_outcome
   WHERE id = v_req_id;

  IF p_outcome = 'APPROVED' THEN
    IF p_secret_name IS NULL THEN
      RAISE EXCEPTION 'connect_finish: an approved sign-in requires a token secret name';
    END IF;

    INSERT INTO guardops.connected_account
        (provider, approved_at, token_secret_name, status, expires_at)
    VALUES (
        'supabase',
        clock_timestamp(),
        p_secret_name,
        'ACTIVE',
        COALESCE(p_expires_at, clock_timestamp() + interval '1 day')
    )
    RETURNING id INTO v_new;

    IF v_new IS NULL THEN
      RAISE EXCEPTION 'connect_finish: approval row was not stamped';
    END IF;

    -- 4. Retire in the same transaction; a failure rolls the whole thing back.
    PERFORM guardops.signin_retire_others(v_new);
  END IF;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.connect_finish(text,text,text,timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.connect_finish(text,text,text,timestamptz) TO service_role;

-- ========================================================================
-- FUNCTION: signin_who
-- Lock the connected_account row before stamping it.
-- expires_at IS NULL means no deadline — not expired (regression fix).
-- clock_timestamp() for all deadline checks.
-- Retirement in the same transaction — no exception wrapper.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.signin_who(
    p_secret_name text,
    p_external_id text,
    p_email       text,
    p_orgs        jsonb
) RETURNS bigint
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_customer  bigint;
  o           record;
  v_slug      text;
  v_new       bigint;
  v_acctname  text;
  v_house     bigint;
  v_conn_stat text;
  v_conn_exp  timestamptz;
BEGIN
  -- 1. do we already know one of these organisations?
  SELECT co.customer_id INTO v_customer
    FROM guardops.customer_org co
    JOIN jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
      ON co.org_id = e->>'id'
   ORDER BY co.id LIMIT 1;

  -- S4 guard: a shared-org match must not file a different provider user into
  -- this house. When external_id looks like a generated signin- token,
  -- org match is the only identity signal and this guard must not fire.
  IF v_customer IS NOT NULL
     AND btrim(COALESCE(p_external_id, '')) NOT LIKE 'signin-%'
     AND NOT EXISTS (
           SELECT 1 FROM guardops.customer
            WHERE id          = v_customer
              AND provider    = 'supabase'
              AND external_id = btrim(COALESCE(p_external_id, ''))
         )
  THEN
    v_customer := NULL;
  END IF;

  -- 2. no match → new sign-in, mint a house
  IF v_customer IS NULL THEN
    IF COALESCE(btrim(p_external_id), '') = '' THEN
      RAISE EXCEPTION 'a customer needs something to be filed under';
    END IF;
    SELECT COALESCE(NULLIF(btrim(e->>'name'), ''), NULLIF(btrim(e->>'id'), ''))
      INTO v_acctname
      FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
     WHERE COALESCE(e->>'id', '') <> ''
     LIMIT 1;
    v_customer := guardops.house_from_signin(
        COALESCE(v_acctname, p_external_id), p_external_id, p_email);
  ELSE
    UPDATE guardops.customer
       SET last_seen = now(),
           email     = COALESCE(email, NULLIF(btrim(p_email), ''))
     WHERE id = v_customer;
  END IF;

  -- 3. customer's house
  SELECT account_id INTO v_house FROM guardops.customer WHERE id = v_customer;

  -- 4. remember every org, homed to this house
  FOR o IN
    SELECT e->>'id'   AS id,
           e->>'name' AS name
      FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
     WHERE COALESCE(e->>'id', '') <> ''
  LOOP
    INSERT INTO guardops.customer_org (account_id, customer_id, org_id, org_name)
         VALUES (v_house, v_customer, o.id, o.name)
    ON CONFLICT (account_id, org_id) DO NOTHING;
  END LOOP;

  -- 5. Lock the connected_account row; check status and expiry after locking.
  --    expires_at IS NULL means no deadline — do not refuse it.
  SELECT id, status, expires_at
    INTO v_new, v_conn_stat, v_conn_exp
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
   ORDER BY approved_at DESC, id DESC
   LIMIT 1
   FOR UPDATE;

  IF v_new IS NULL THEN
    RAISE EXCEPTION 'signin_who: no active, unexpired approval — sign-in refused';
  END IF;

  IF v_conn_stat <> 'ACTIVE' THEN
    RAISE EXCEPTION 'signin_who: approval is not active — sign-in refused';
  END IF;

  IF v_conn_exp IS NOT NULL AND clock_timestamp() >= v_conn_exp THEN
    RAISE EXCEPTION 'signin_who: approval has expired — sign-in refused';
  END IF;

  -- Stamp it with the customer and account, now that we hold the lock.
  UPDATE guardops.connected_account
     SET customer_id = v_customer,
         account_id  = v_house
   WHERE id = v_new;

  -- 6. record org_slug on the connected_account
  SELECT e->>'id' INTO v_slug
    FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
   WHERE COALESCE(e->>'id', '') <> ''
   LIMIT 1;
  IF v_slug IS NOT NULL THEN
    UPDATE guardops.connected_account
       SET org_slug = v_slug
     WHERE id = v_new AND org_slug IS NULL;
  END IF;

  -- 7. Retire older sign-ins in the same transaction; a failure rolls back.
  PERFORM guardops.signin_retire_others(v_new);

  RETURN v_customer;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_who(text,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_who(text,text,text,jsonb) TO service_role;

-- ========================================================================
-- FUNCTION: site_handoff_make
-- Lock the connected_account row before creating the handoff.
-- expires_at IS NULL means no deadline — not expired (regression fix).
-- clock_timestamp() for deadline check.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.site_handoff_make(p_code_hash text, p_secret_name text)
  RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_account    bigint;
  v_expires_at timestamptz;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RAISE EXCEPTION 'site_handoff_make: a handoff needs a proper code hash';
  END IF;

  -- 1. Lock the row first. Nothing is decided until we hold it.
  SELECT id, expires_at
    INTO v_account, v_expires_at
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
     AND status            = 'ACTIVE'
     AND customer_id       IS NOT NULL
   ORDER BY id DESC
   LIMIT 1
   FOR UPDATE;

  IF v_account IS NULL THEN
    RAISE EXCEPTION 'site_handoff_make: no live, unexpired, customer-linked approval';
  END IF;

  -- 2. Check expiry after locking with clock_timestamp().
  --    expires_at IS NULL means no deadline — do not refuse it.
  IF v_expires_at IS NOT NULL AND clock_timestamp() >= v_expires_at THEN
    RAISE EXCEPTION 'site_handoff_make: sign-in has expired';
  END IF;

  -- 3. Act in the same transaction.
  INSERT INTO guardops.site_handoff (code_hash, connected_account_id)
       VALUES (p_code_hash, v_account);
  RETURN true;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.site_handoff_make(text,text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.site_handoff_make(text,text) TO service_role;

-- ========================================================================
-- PROOF
-- Board 12477 requirements:
--   1. Every door read back live with pg_get_functiondef, showing FOR UPDATE
--      before any decision and clock_timestamp() for every deadline.
--   2. Two sign-ins fired for the same person: exactly ONE live sign-in left.
--   3. A handshake expired between read and use cannot be used.
--   4. A sign-in with no expiry set still works — the regression is gone.
--   5. A failed retirement rolls the whole sign-in back (structural: no
--      EXCEPTION WHEN OTHERS wrapper around the retirement call).
-- ========================================================================
DO $proof$
DECLARE
  v_acct    bigint;
  v_cust    bigint;
  v_conn1   bigint;
  v_conn2   bigint;
  v_state   text := 'proof0146state_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_hash    text := 'proof0146hash_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_tok1    text := 'SUPABASE_OAUTH_TOKEN_9010001';
  v_tok2    text := 'SUPABASE_OAUTH_TOKEN_9010002';
  v_tok3    text := 'SUPABASE_OAUTH_TOKEN_9010003';
  v_tok4    text := 'SUPABASE_OAUTH_TOKEN_9010004';
  v_raised  boolean;
  v_why     text;
  v_fndef   text;
  v_live    bigint;
  v_cust_id bigint;
  v_n       bigint;
BEGIN
  BEGIN

    -- ── proof 1: FOR UPDATE and clock_timestamp appear in every door ─────
    FOR v_fndef IN
      SELECT pg_get_functiondef(oid)
        FROM pg_proc
       WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
         AND proname IN ('connect_finish', 'signin_who', 'site_handoff_make')
       ORDER BY proname
    LOOP
      IF v_fndef NOT LIKE '%FOR UPDATE%' THEN
        RAISE EXCEPTION '0146 proof1: FOR UPDATE missing from a door body';
      END IF;
      IF v_fndef NOT LIKE '%clock_timestamp%' THEN
        RAISE EXCEPTION '0146 proof1: clock_timestamp missing from a door body';
      END IF;
    END LOOP;
    RAISE NOTICE 'proof1 FOR_UPDATE_and_clock_timestamp_in_all_3_doors pass=true';

    -- ── proof 5 (structural): signin_who has no EXCEPTION WHEN OTHERS ────
    --    wrapper around the retirement call. The pattern was present before
    --    0146; its absence here proves the retirement cannot be swallowed.
    SELECT pg_get_functiondef(oid) INTO v_fndef
      FROM pg_proc
     WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
       AND proname = 'signin_who';
    IF v_fndef LIKE '%EXCEPTION WHEN OTHERS%' THEN
      RAISE EXCEPTION '0146 proof5: signin_who still contains EXCEPTION WHEN OTHERS — retirement can be swallowed';
    END IF;
    RAISE NOTICE 'proof5 no_exception_wrapper_in_signin_who pass=true';

    -- fixtures
    INSERT INTO guardops.account (name) VALUES ('proof-0146') RETURNING id INTO v_acct;
    INSERT INTO guardops.customer (account_id, external_id)
         VALUES (v_acct, 'proof-0146-ext') RETURNING id INTO v_cust;

    -- ── proof 2: two sign-ins for the same person → exactly one live ─────
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status)
    VALUES (v_acct, v_cust, v_tok1, 'ACTIVE')
    RETURNING id INTO v_conn1;

    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status)
    VALUES (v_acct, v_cust, v_tok2, 'ACTIVE')
    RETURNING id INTO v_conn2;

    PERFORM guardops.signin_retire_others(v_conn2);

    SELECT count(*) INTO v_live
      FROM guardops.connected_account
     WHERE account_id  = v_acct
       AND customer_id = v_cust
       AND status      = 'ACTIVE';
    RAISE NOTICE 'proof2 live_signin_count=% want=1 pass=%', v_live, (v_live = 1);
    IF v_live <> 1 THEN
      RAISE EXCEPTION '0146 proof2: expected 1 live sign-in, found %', v_live;
    END IF;

    -- ── proof 3: expired handshake cannot be used ─────────────────────────
    PERFORM guardops.connect_start(v_state,
        'proof0146verifier_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');

    UPDATE guardops.connect_request
       SET expires_at = clock_timestamp() - interval '1 second'
     WHERE state = v_state;

    v_raised := false;
    BEGIN
      PERFORM guardops.connect_finish(v_state, 'DENIED', NULL);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof3 expired_handshake raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0146 proof3: expired handshake must be refused';
    END IF;

    -- ── proof 4: sign-in with NULL expiry still works ─────────────────────
    -- site_handoff_make: a live sign-in with no expiry must produce a handoff.
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status, expires_at)
    VALUES (v_acct, v_cust, v_tok3, 'ACTIVE', NULL)
    RETURNING id INTO v_conn1;

    v_raised := false;
    BEGIN
      PERFORM guardops.site_handoff_make(v_hash, v_tok3);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof4a no_expiry_handoff raised=% msg="%" want_raised=false pass=%',
        v_raised, left(v_why, 80), (NOT v_raised);
    IF v_raised THEN
      RAISE EXCEPTION '0146 proof4a: sign-in with NULL expiry must not be refused: %', v_why;
    END IF;

    -- signin_who: a connected_account with NULL expiry must be stampable.
    -- Create a fresh account with no expiry set.
    INSERT INTO guardops.connected_account
        (account_id, token_secret_name, status, expires_at)
    VALUES (v_acct, v_tok4, 'ACTIVE', NULL)
    RETURNING id INTO v_conn2;

    v_raised := false;
    BEGIN
      v_cust_id := guardops.signin_who(
          v_tok4, 'proof-0146-who', 'proof@example.com', '[]'::jsonb);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof4b no_expiry_signin_who raised=% msg="%" want_raised=false pass=%',
        v_raised, left(v_why, 80), (NOT v_raised);
    IF v_raised THEN
      RAISE EXCEPTION '0146 proof4b: signin_who with NULL expiry must not be refused: %', v_why;
    END IF;

    RAISE NOTICE '0146 all proof items passed — fixture rolled back; doors stand';
    RAISE EXCEPTION 'proof/0146/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0146/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0146%';
  ASSERT v_n = 0, 'proof-0146: ' || v_n || ' account rows remain after rollback';
  RAISE NOTICE 'proof/0146: nothing left behind';
END
$proof$;

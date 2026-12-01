-- migrations/0145_a_signin_needs_a_live_approval.sql
-- Board 12475 part two. Five holes in the sign-in doors.
--
-- Hole 1 (site_handoff_make):  handoff allowed with no unexpired, customer-linked approval.
-- Hole 2 (connect_finish):     APPROVED sign-in could finish with no ACTIVE row stamped.
-- Hole 3 (signin_who):         connected_account stamped without checking its expiry.
-- Hole 4 (connect_finish):     APPROVED sign-in allowed with no token secret name.
-- Hole 5 (signin_who):         failed stamp (v_new IS NULL) silently returned a customer.

-- ========================================================================
-- FUNCTION: connect_finish  (holes 2 and 4)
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
  v_new bigint;
BEGIN
  UPDATE guardops.connect_request
     SET finished_at = now(),
         outcome     = p_outcome
   WHERE state       = p_state
     AND finished_at IS NULL
     AND expires_at  > now();

  IF NOT FOUND THEN
    RAISE EXCEPTION 'connect_finish: handshake not found, already finished, or expired';
  END IF;

  IF p_outcome = 'APPROVED' THEN
    -- Hole 4: an approved sign-in requires a token secret name
    IF p_secret_name IS NULL THEN
      RAISE EXCEPTION 'connect_finish: an approved sign-in requires a token secret name';
    END IF;

    INSERT INTO guardops.connected_account
        (provider, approved_at, token_secret_name, status, expires_at)
    VALUES (
        'supabase',
        now(),
        p_secret_name,
        'ACTIVE',
        COALESCE(p_expires_at, now() + interval '1 day')
    )
    RETURNING id INTO v_new;

    -- Hole 2: an approved sign-in must stamp an ACTIVE row
    IF v_new IS NULL THEN
      RAISE EXCEPTION 'connect_finish: approval row was not stamped';
    END IF;

    BEGIN
      PERFORM guardops.signin_retire_others(v_new);
    EXCEPTION WHEN OTHERS THEN
      RAISE WARNING '[ONE SIGN-IN] could not retire earlier sign-ins behind %: %',
          v_new, left(SQLERRM, 200);
    END;
  END IF;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.connect_finish(text,text,text,timestamptz) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.connect_finish(text,text,text,timestamptz) TO service_role;

-- ========================================================================
-- FUNCTION: signin_who  (holes 3 and 5)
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
  v_customer bigint;
  o          record;
  v_slug     text;
  v_new      bigint;
  v_acctname text;
  v_house    bigint;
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

  -- 5. stamp the connected_account and re-home it to the customer's house.
  --    Hole 3: check expiry here, not only on read.
  WITH stamped AS (
    UPDATE guardops.connected_account
       SET customer_id = v_customer,
           account_id  = v_house
     WHERE token_secret_name = p_secret_name
       AND expires_at        > now()
    RETURNING id, status, approved_at
  )
  SELECT s.id INTO v_new
    FROM stamped s
   WHERE s.status = 'ACTIVE'
   ORDER BY s.approved_at DESC, s.id DESC
   LIMIT 1;

  -- Hole 5: a failed stamp must not silently succeed
  IF v_new IS NULL THEN
    RAISE EXCEPTION 'signin_who: no active, unexpired approval — sign-in refused';
  END IF;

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

  -- 7. retire older sign-ins
  BEGIN
    PERFORM guardops.signin_retire_others(v_new);
  EXCEPTION WHEN OTHERS THEN
    RAISE WARNING '[ONE SIGN-IN] could not retire earlier sign-ins behind %: %',
        v_new, left(SQLERRM, 200);
  END;

  RETURN v_customer;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_who(text,text,text,jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_who(text,text,text,jsonb) TO service_role;

-- ========================================================================
-- FUNCTION: site_handoff_make  (hole 1)
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.site_handoff_make(p_code_hash text, p_secret_name text)
  RETURNS boolean
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_account bigint;
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RAISE EXCEPTION 'site_handoff_make: a handoff needs a proper code hash';
  END IF;

  -- Hole 1: require an unexpired approval linked to a known customer.
  SELECT id INTO v_account
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
     AND status            = 'ACTIVE'
     AND expires_at        > now()
     AND customer_id       IS NOT NULL
   ORDER BY id DESC LIMIT 1;

  IF v_account IS NULL THEN
    RAISE EXCEPTION 'site_handoff_make: no live, unexpired, customer-linked approval';
  END IF;

  INSERT INTO guardops.site_handoff (code_hash, connected_account_id)
       VALUES (p_code_hash, v_account);
  RETURN true;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.site_handoff_make(text,text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.site_handoff_make(text,text) TO service_role;

-- ========================================================================
-- PROOF
-- Board proof requirements:
--   3. A handoff attempted with no approval behind it is refused.
--   4. A sign-in attempted with no active approval is refused.
--   5. An expired handshake cannot be moved to any other state.
--   6. The sign-in doors are read back live with pg_get_functiondef.
-- ========================================================================
DO $proof$
DECLARE
  v_acct    bigint;
  v_cust    bigint;
  v_conn    bigint;
  v_state   text := 'proof0145state_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_hash    text := 'proof0145hash_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_tok     text := 'SUPABASE_OAUTH_TOKEN_9000145';
  v_tok2    text := 'SUPABASE_OAUTH_TOKEN_9000146';
  v_raised  boolean;
  v_why     text;
  v_fndef   text;
  v_count   bigint;
  v_cust_id bigint;
  v_n       bigint;
BEGIN
  BEGIN

    -- fixtures
    INSERT INTO guardops.account (name) VALUES ('proof-0145') RETURNING id INTO v_acct;
    INSERT INTO guardops.customer (account_id, external_id)
         VALUES (v_acct, 'proof-0145-ext') RETURNING id INTO v_cust;

    -- ── proof 3a: handoff refused — approval is expired ──────────────────
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status, expires_at)
    VALUES (v_acct, v_cust, v_tok, 'ACTIVE', now() - interval '1 second')
    RETURNING id INTO v_conn;

    v_raised := false;
    BEGIN
      PERFORM guardops.site_handoff_make(v_hash, v_tok);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof3a handoff_expired raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0145 proof3a: expired approval must be refused';
    END IF;

    -- ── proof 3b: handoff refused — customer_id IS NULL ──────────────────
    INSERT INTO guardops.connected_account
        (account_id, token_secret_name, status, expires_at)
    VALUES (v_acct, v_tok2, 'ACTIVE', now() + interval '1 hour')
    RETURNING id INTO v_conn;

    v_raised := false;
    BEGIN
      PERFORM guardops.site_handoff_make(v_hash, v_tok2);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof3b handoff_no_customer raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0145 proof3b: unlinked approval must be refused';
    END IF;

    -- ── proof 4a: connect_finish APPROVED with no secret name refused ─────
    PERFORM guardops.connect_start(v_state,
        'proof0145verifier_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa');

    v_raised := false;
    BEGIN
      PERFORM guardops.connect_finish(v_state, 'APPROVED', NULL);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof4a approved_no_secret raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0145 proof4a: APPROVED with no secret must be refused';
    END IF;

    -- ── proof 5a: expired connect_request cannot be finished ─────────────
    -- connect_start row is still open (proof4a raised before finishing it);
    -- expire it manually then try to finish
    UPDATE guardops.connect_request
       SET expires_at = now() - interval '1 second'
     WHERE state = v_state;

    v_raised := false;
    BEGIN
      PERFORM guardops.connect_finish(v_state, 'DENIED', NULL);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof5a expired_request raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0145 proof5a: expired connect_request must not change state';
    END IF;

    -- ── proof 5b: expired connected_account cannot be stamped by signin_who ─
    -- v_tok already has expires_at in the past (from proof3a fixture)
    v_raised := false;
    BEGIN
      v_cust_id := guardops.signin_who(
          v_tok, 'proof-0145-ext', 'proof@example.com', '[]'::jsonb);
    EXCEPTION WHEN OTHERS THEN
      v_raised := true; v_why := SQLERRM;
    END;
    RAISE NOTICE 'proof5b signin_expired_account raised=% msg="%" want_raised=true pass=%',
        v_raised, left(v_why, 80), v_raised;
    IF NOT v_raised THEN
      RAISE EXCEPTION '0145 proof5b: expired connected_account must not be stamped';
    END IF;

    -- ── proof 6: all three updated doors readable via pg_get_functiondef ──
    SELECT count(*) INTO v_count
      FROM pg_proc
     WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
       AND proname IN ('connect_finish', 'signin_who', 'site_handoff_make');
    RAISE NOTICE 'proof6 door_count=% want=3 pass=%', v_count, (v_count = 3);
    IF v_count <> 3 THEN
      RAISE EXCEPTION '0145 proof6: expected 3 doors, found %', v_count;
    END IF;
    FOR v_fndef IN
      SELECT pg_get_functiondef(oid)
        FROM pg_proc
       WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
         AND proname IN ('connect_finish', 'signin_who', 'site_handoff_make')
       ORDER BY proname
    LOOP
      IF v_fndef IS NULL OR length(v_fndef) < 50 THEN
        RAISE EXCEPTION '0145 proof6: a door body is missing or too short';
      END IF;
    END LOOP;
    RAISE NOTICE 'proof6 all_3_doors_readable pass=true';

    -- ── anon has no EXECUTE on any updated door ───────────────────────────
    IF has_function_privilege('anon',
        'guardops.connect_finish(text,text,text,timestamp with time zone)', 'EXECUTE') THEN
      RAISE EXCEPTION '0145: anon must not execute connect_finish';
    END IF;
    IF has_function_privilege('anon',
        'guardops.signin_who(text,text,text,jsonb)', 'EXECUTE') THEN
      RAISE EXCEPTION '0145: anon must not execute signin_who';
    END IF;
    IF has_function_privilege('anon',
        'guardops.site_handoff_make(text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0145: anon must not execute site_handoff_make';
    END IF;
    RAISE NOTICE 'proof_acl anon_no_execute pass=true';

    RAISE NOTICE '0145 all proof items passed — fixture rolled back; doors stand';
    RAISE EXCEPTION 'proof/0145/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0145/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0145%';
  ASSERT v_n = 0, 'proof-0145: ' || v_n || ' account rows remain after rollback';
  RAISE NOTICE 'proof/0145: nothing left behind';
END
$proof$;

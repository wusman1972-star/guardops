-- migrations/0147_the_start_page_can_redeem_a_handoff.sql
-- Board 12493. Four things.
--
-- 1. guardops.signin_abort — cleans up after a failed sign-in by revoking the
--    connected_account and deleting the sealed vault token.  Called by the
--    connect-supabase edge function on every failure path after the token is sealed.
--
-- 2. guardops.site_handoff_take / public.site_handoff_take — the door start.html
--    calls to redeem the handoff code.  Runs on the CLEAN project
--    (mfysxqhediepzohzhufp) where site_handoff_make also writes its rows, so the
--    code is looked for where it was written.
--
-- 3. guardops.signin_who — primary-org-only identity for signin-org: inputs.
--    Secondary org links recorded from earlier multi-org sign-ins must not route
--    a different organisation's user into an existing account.  For signin-org:
--    external IDs the org-link lookup is skipped entirely; identity is the
--    external_id key alone.
--
-- 4. guardops.signin_who — accept PENDING_SIGNIN (what connect_finish creates)
--    and promote to ACTIVE after linking.  Also: returning customer with no org
--    links is found by external_id fallback (step 1b), not minted fresh.

-- ========================================================================
-- FUNCTION: signin_abort (guardops schema, service_role)
-- Called by the edge function on every failure path after the token is sealed.
-- Revokes any connected_account created with this secret, marks the
-- connect_request as refused if still open, and deletes the vault secret.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.signin_abort(p_state text, p_secret_name text)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
BEGIN
  -- Revoke any approval created with this token so it cannot be used or counted.
  UPDATE guardops.connected_account
     SET status = 'REVOKED'
   WHERE token_secret_name = p_secret_name
     AND status IN ('PENDING_SIGNIN', 'ACTIVE');

  -- Mark the connect_request as refused if it never received a final outcome.
  UPDATE guardops.connect_request
     SET finished_at = clock_timestamp(),
         outcome     = 'REFUSED'
   WHERE state       = p_state
     AND finished_at IS NULL;

  -- Delete the sealed vault secret so no orphan token is left behind.
  IF p_secret_name ~ '^SUPABASE_OAUTH_TOKEN_[0-9]+(_[A-Za-z0-9_-]+)?$' THEN
    DELETE FROM vault.secrets WHERE name = p_secret_name;
  END IF;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_abort(text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_abort(text, text) TO service_role;

-- ========================================================================
-- FUNCTION: signin_abort (public wrapper — callable by edge function via REST)
-- ========================================================================
CREATE OR REPLACE FUNCTION public.signin_abort(p_state text, p_secret_name text)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.signin_abort(p_state, p_secret_name);
$$;
REVOKE ALL     ON FUNCTION public.signin_abort(text, text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.signin_abort(text, text) TO service_role;

-- ========================================================================
-- FUNCTION: site_handoff_take (guardops schema, service_role)
-- ========================================================================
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
BEGIN
  IF p_code_hash IS NULL OR length(p_code_hash) < 32 THEN
    RETURN jsonb_build_object('ok', false, 'why', 'invalid code');
  END IF;

  -- Lock the row first. Nothing is decided until we hold it.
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

  -- Check expiry after locking with clock_timestamp().
  IF clock_timestamp() >= v_hand.expires_at THEN
    RETURN jsonb_build_object('ok', false, 'why', 'too late');
  END IF;

  -- Act in the same transaction.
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

  RETURN jsonb_build_object('ok', true, 'customer_id', v_cust, 'account_id', v_acct);
END;
$$;
REVOKE ALL     ON FUNCTION guardops.site_handoff_take(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.site_handoff_take(text) TO service_role;

-- ========================================================================
-- FUNCTION: site_handoff_take (public wrapper — callable by anon via REST)
-- ========================================================================
CREATE OR REPLACE FUNCTION public.site_handoff_take(p_code_hash text)
  RETURNS jsonb
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.site_handoff_take(p_code_hash);
$$;
REVOKE ALL     ON FUNCTION public.site_handoff_take(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.site_handoff_take(text) TO anon, authenticated;

-- ========================================================================
-- FUNCTION: signin_who — primary-org identity + PENDING_SIGNIN support
--
-- Board 12493 items 3 and 4:
--   3. For signin-org: external IDs the org-link lookup (step 1) is skipped.
--      The external_id IS the identity; secondary org links filed during an
--      earlier multi-org sign-in must not route a different user into that account.
--   4. A returning customer with no org links is found by external_id match
--      (step 1b), not minted as a new customer.  The proof uses IS DISTINCT FROM
--      so a NULL result correctly fails the assertion.
--
-- Also brings the status check into line with what connect_finish creates:
--   connect_finish sets status = 'PENDING_SIGNIN'.  signin_who must accept it and
--   promote to 'ACTIVE' after linking the customer.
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
  -- 1. Org-link lookup — only for non-signin-org: external IDs.
  --    For signin-org: inputs the external_id IS the stable identity key.
  --    Skipping this lookup prevents secondary org links (filed from an
  --    earlier multi-org sign-in) from routing a different user into that account.
  IF btrim(COALESCE(p_external_id, '')) NOT LIKE 'signin-org:%' THEN
    SELECT co.customer_id INTO v_customer
      FROM guardops.customer_org co
      JOIN jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
        ON co.org_id = e->>'id'
     ORDER BY co.id LIMIT 1;

    -- S4 guard: a shared-org match must not file a different provider user here.
    IF v_customer IS NOT NULL
       AND NOT EXISTS (
             SELECT 1 FROM guardops.customer
              WHERE id          = v_customer
                AND provider    = 'supabase'
                AND external_id = btrim(COALESCE(p_external_id, ''))
           )
    THEN
      v_customer := NULL;
    END IF;
  END IF;

  -- 1b. Match by their own stable external_id.
  --     For signin-org: IDs this is the primary lookup.
  --     For others it is the fallback when no org link was found.
  --     A returning customer with no org links lands here, not in step 2.
  IF v_customer IS NULL AND btrim(COALESCE(p_external_id, '')) <> '' THEN
    SELECT id INTO v_customer
      FROM guardops.customer
     WHERE provider    = 'supabase'
       AND external_id = btrim(p_external_id);
  END IF;

  -- 2. No match → new sign-in, mint a house.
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

  -- 3. Customer's house.
  SELECT account_id INTO v_house FROM guardops.customer WHERE id = v_customer;

  -- 4. Remember every org, homed to this house.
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

  -- 5. Accept PENDING_SIGNIN (newly approved, not yet linked) or ACTIVE (re-sign-in).
  --    Lock the row, check expiry, then promote to ACTIVE after linking.
  SELECT id, status, expires_at
    INTO v_new, v_conn_stat, v_conn_exp
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
     AND status IN ('ACTIVE', 'PENDING_SIGNIN')
   ORDER BY approved_at DESC, id DESC
   LIMIT 1
   FOR UPDATE;

  IF v_new IS NULL THEN
    RAISE EXCEPTION 'signin_who: no active approval — sign-in refused';
  END IF;

  IF v_conn_exp IS NOT NULL AND clock_timestamp() >= v_conn_exp THEN
    RAISE EXCEPTION 'signin_who: approval has expired — sign-in refused';
  END IF;

  -- Stamp the connected_account with the customer and account; promote to ACTIVE.
  UPDATE guardops.connected_account
     SET customer_id = v_customer,
         account_id  = v_house,
         status      = 'ACTIVE'
   WHERE id = v_new;

  -- 6. Record org_slug on the connected_account.
  SELECT e->>'id' INTO v_slug
    FROM jsonb_array_elements(COALESCE(p_orgs, '[]'::jsonb)) e
   WHERE COALESCE(e->>'id', '') <> ''
   LIMIT 1;
  IF v_slug IS NOT NULL THEN
    UPDATE guardops.connected_account
       SET org_slug = v_slug
     WHERE id = v_new AND org_slug IS NULL;
  END IF;

  -- 7. Retirement is NOT done here — it is done by the caller (edge function)
  --    after the handoff is confirmed, so a failed handoff_make does not leave
  --    the customer with no live sessions.  Call public.signin_retire separately.

  RETURN v_customer;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_who(text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_who(text, text, text, jsonb) TO service_role;

-- ========================================================================
-- FUNCTION: signin_who (public wrapper — callable by edge function via REST)
-- ========================================================================
CREATE OR REPLACE FUNCTION public.signin_who(
    p_secret_name text,
    p_external_id text,
    p_email       text,
    p_orgs        jsonb
) RETURNS bigint
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.signin_who(p_secret_name, p_external_id, p_email, p_orgs);
$$;
REVOKE ALL     ON FUNCTION public.signin_who(text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.signin_who(text, text, text, jsonb) TO service_role;

-- ========================================================================
-- FUNCTION: signin_retire (guardops schema + public wrapper)
-- Called by the edge function after site_handoff_make succeeds.
-- Finds the ACTIVE connected_account for the given secret and retires others.
-- Separated from signin_who so retirement only fires after the handoff is
-- confirmed — a failed handoff_make leaves the customer's prior sessions live.
-- ========================================================================
CREATE OR REPLACE FUNCTION guardops.signin_retire(p_secret_name text)
  RETURNS void
  LANGUAGE plpgsql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
DECLARE
  v_conn_id bigint;
BEGIN
  SELECT id INTO v_conn_id
    FROM guardops.connected_account
   WHERE token_secret_name = p_secret_name
     AND status = 'ACTIVE'
   ORDER BY approved_at DESC, id DESC
   LIMIT 1;

  IF v_conn_id IS NOT NULL THEN
    PERFORM guardops.signin_retire_others(v_conn_id);
  END IF;
END;
$$;
REVOKE ALL     ON FUNCTION guardops.signin_retire(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_retire(text) TO service_role;

-- ========================================================================
-- FUNCTION: signin_retire (public wrapper — callable by edge function via REST)
-- ========================================================================
CREATE OR REPLACE FUNCTION public.signin_retire(p_secret_name text)
  RETURNS void
  LANGUAGE sql
  SECURITY DEFINER
  SET search_path TO ''
AS $$
  SELECT guardops.signin_retire(p_secret_name);
$$;
REVOKE ALL     ON FUNCTION public.signin_retire(text) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION public.signin_retire(text) TO service_role;

-- ========================================================================
-- PROOF
-- Board 12493 requirements:
--   1. signin_abort revokes the connected_account and deletes the vault secret.
--   2. site_handoff_take (on this CLEAN project) finds and redeems a handoff
--      row written by site_handoff_make on the same project.
--   3. A sign-in for org_B alone does not land in the account of a customer
--      who has org_B only as a secondary link.
--   4. A returning customer with no org links is found by external_id, not
--      minted as a new customer.  IS DISTINCT FROM ensures a NULL result fails.
-- Also from board 12488:
--   site_handoff_take locks first, works once, refuses expired codes, and
--   anon can call the public wrapper.
-- ========================================================================
DO $proof$
DECLARE
  v_acct    bigint;
  v_cust    bigint;
  v_conn    bigint;
  v_hash    text := 'proof0147hash_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  v_hash2   text := 'proof0147hash_bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
  v_tok     text := 'SUPABASE_OAUTH_TOKEN_9020001';
  v_tok2    text := 'SUPABASE_OAUTH_TOKEN_9020002';
  v_result  jsonb;
  v_cust2   bigint;
  v_fndef   text;
  v_n       bigint;
  v_acct3   bigint;
  v_cust3   bigint;
BEGIN
  BEGIN

    -- proof 1: FOR UPDATE and clock_timestamp in site_handoff_take body
    SELECT pg_get_functiondef(oid) INTO v_fndef
      FROM pg_proc
     WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
       AND proname = 'site_handoff_take';
    IF v_fndef NOT LIKE '%FOR UPDATE%' THEN
      RAISE EXCEPTION '0147 proof1: FOR UPDATE missing from site_handoff_take';
    END IF;
    IF v_fndef NOT LIKE '%clock_timestamp%' THEN
      RAISE EXCEPTION '0147 proof1: clock_timestamp missing from site_handoff_take';
    END IF;
    RAISE NOTICE 'proof1 FOR_UPDATE_and_clock_timestamp pass=true';

    -- fixture
    INSERT INTO guardops.account (name) VALUES ('proof-0147') RETURNING id INTO v_acct;
    INSERT INTO guardops.customer (account_id, external_id)
         VALUES (v_acct, 'proof-0147-ext') RETURNING id INTO v_cust;
    -- site_handoff_make requires ACTIVE + customer_id; reflect the real flow.
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status)
    VALUES (v_acct, v_cust, v_tok, 'ACTIVE')
    RETURNING id INTO v_conn;
    INSERT INTO guardops.site_handoff (code_hash, connected_account_id)
         VALUES (v_hash, v_conn);

    -- proof 2a: first handoff take returns ok=true (CLEAN project — same DB as site_handoff_make)
    v_result := guardops.site_handoff_take(v_hash);
    RAISE NOTICE 'proof2a first_take=% want_ok=true pass=%', v_result, (v_result->>'ok' IS NOT DISTINCT FROM 'true');
    IF (v_result->>'ok') IS DISTINCT FROM 'true' THEN
      RAISE EXCEPTION '0147 proof2a: first site_handoff_take must return ok=true, got %', v_result;
    END IF;

    -- proof 2b: second call returns already_used
    v_result := guardops.site_handoff_take(v_hash);
    RAISE NOTICE 'proof2b second_take=% want_already_used pass=%', v_result, (v_result->>'why' IS NOT DISTINCT FROM 'already used');
    IF (v_result->>'why') IS DISTINCT FROM 'already used' THEN
      RAISE EXCEPTION '0147 proof2b: second take must return already_used, got %', v_result;
    END IF;
    RAISE NOTICE 'proof2 handoff_on_clean_project pass=true';

    -- proof 3: expired code is refused in plain words
    INSERT INTO guardops.site_handoff (code_hash, connected_account_id, expires_at)
         VALUES (v_hash2, v_conn, clock_timestamp() - interval '1 second');
    v_result := guardops.site_handoff_take(v_hash2);
    RAISE NOTICE 'proof3 expired_take=% want_too_late pass=%', v_result, (v_result->>'why' IS NOT DISTINCT FROM 'too late');
    IF (v_result->>'why') IS DISTINCT FROM 'too late' THEN
      RAISE EXCEPTION '0147 proof3: expired code must return too_late, got %', v_result;
    END IF;

    -- proof 4: anon can call public.site_handoff_take, not guardops.site_handoff_take
    IF NOT has_function_privilege('anon', 'public.site_handoff_take(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof4: anon must have EXECUTE on public.site_handoff_take';
    END IF;
    IF has_function_privilege('anon', 'guardops.site_handoff_take(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof4: anon must not have EXECUTE on guardops.site_handoff_take';
    END IF;
    RAISE NOTICE 'proof4 anon_grant pass=true';

    -- proof_abort: signin_abort revokes the connected_account and deletes the vault secret.
    -- Covers board 12493 item 1 — the edge function calls this on every failure path
    -- after the token is sealed.
    PERFORM guardops.secret_seal('SUPABASE_OAUTH_TOKEN_9020003', '{"t":"proof"}', 'proof-abort-0147');
    INSERT INTO guardops.connected_account (account_id, token_secret_name, status)
         VALUES (v_acct, 'SUPABASE_OAUTH_TOKEN_9020003', 'PENDING_SIGNIN')
         RETURNING id INTO v_conn;
    PERFORM guardops.signin_abort('proof-state-9020003', 'SUPABASE_OAUTH_TOKEN_9020003');
    IF NOT EXISTS (
      SELECT 1 FROM guardops.connected_account WHERE id = v_conn AND status = 'REVOKED'
    ) THEN
      RAISE EXCEPTION '0147 proof_abort: connected_account must be REVOKED after abort, status=%',
        (SELECT status FROM guardops.connected_account WHERE id = v_conn);
    END IF;
    IF EXISTS (SELECT 1 FROM vault.secrets WHERE name = 'SUPABASE_OAUTH_TOKEN_9020003') THEN
      RAISE EXCEPTION '0147 proof_abort: vault secret must be deleted after abort';
    END IF;
    RAISE NOTICE 'proof_abort signin_abort pass=true';

    -- proof 5: a returning customer with no org links is found by external_id, not minted new.
    -- Covers board 12493 item 4.
    INSERT INTO guardops.connected_account
        (account_id, token_secret_name, status)
    VALUES (v_acct, v_tok2, 'PENDING_SIGNIN')
    RETURNING id INTO v_conn;

    v_cust2 := guardops.signin_who(
        v_tok2,
        'proof-0147-ext',      -- existing external_id, no customer_org row
        NULL,
        '[]'::jsonb            -- empty orgs — only external_id can match
    );
    RAISE NOTICE 'proof5 signin_who_by_ext_id cust=% want=% pass=%', v_cust2, v_cust, (v_cust2 IS NOT DISTINCT FROM v_cust);
    IF v_cust2 IS DISTINCT FROM v_cust THEN
      RAISE EXCEPTION '0147 proof5: signin_who must find existing customer by external_id, got % want %', v_cust2, v_cust;
    END IF;
    RAISE NOTICE 'proof5 external_id_fallback pass=true';

    -- proof 6: a sign-in for org_B alone does not land in the account of a customer
    -- who filed org_B as a secondary link from an earlier multi-org sign-in.
    -- Covers board 12493 item 3.
    INSERT INTO guardops.account (name) VALUES ('proof-0147-twoorg') RETURNING id INTO v_acct3;
    INSERT INTO guardops.customer (account_id, external_id)
         VALUES (v_acct3, 'signin-org:proof-orgA-0147') RETURNING id INTO v_cust3;
    -- File BOTH orgs under customer A — simulating a prior multi-org sign-in.
    INSERT INTO guardops.customer_org (account_id, customer_id, org_id)
         VALUES (v_acct3, v_cust3, 'proof-orgA-0147');
    INSERT INTO guardops.customer_org (account_id, customer_id, org_id)
         VALUES (v_acct3, v_cust3, 'proof-orgB-0147');
    -- Create an approval for the orgB-only sign-in.
    INSERT INTO guardops.connected_account (account_id, token_secret_name, status)
         VALUES (v_acct3, 'SUPABASE_OAUTH_TOKEN_9020004', 'PENDING_SIGNIN')
         RETURNING id INTO v_conn;
    -- Sign in for org_B alone: stableId = 'signin-org:proof-orgB-0147'.
    v_cust2 := guardops.signin_who(
        'SUPABASE_OAUTH_TOKEN_9020004',
        'signin-org:proof-orgB-0147',
        NULL,
        '[{"id":"proof-orgB-0147","name":"Org B"}]'::jsonb
    );
    -- Must be a different customer — NOT customer A.
    -- Customer A is under account_A (proof-0147-twoorg).
    -- The orgB-only sign-in must land under its own house.
    IF v_cust2 IS NOT DISTINCT FROM v_cust3 THEN
      RAISE EXCEPTION '0147 proof6: orgB sign-in wrongly returned customer A (%), must be a fresh customer',
        v_cust3;
    END IF;
    -- Also verify the new customer's account differs from account A.
    IF EXISTS (
      SELECT 1 FROM guardops.customer WHERE id = v_cust2 AND account_id = v_acct3
    ) THEN
      RAISE EXCEPTION '0147 proof6: orgB sign-in landed in account A (%), must be a fresh house',
        v_acct3;
    END IF;
    RAISE NOTICE 'proof6 two_org_identity: orgB_customer=% orgA_customer=% orgA_acct=% different=true pass=true',
      v_cust2, v_cust3, v_acct3;

    -- proof_retire_structural: signin_who must NOT contain signin_retire_others;
    -- that call moved to public.signin_retire (CR finding 21).
    SELECT pg_get_functiondef(oid) INTO v_fndef
      FROM pg_proc
     WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'guardops')
       AND proname = 'signin_who'
     ORDER BY oid DESC LIMIT 1;
    IF v_fndef LIKE '%signin_retire_others%' THEN
      RAISE EXCEPTION '0147 proof_retire_structural: signin_who still calls signin_retire_others — CR finding 21 not fixed';
    END IF;
    -- Verify the three public wrappers exist.
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'public') AND proname = 'signin_abort') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: public.signin_abort is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'public') AND proname = 'signin_who') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: public.signin_who is missing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_proc WHERE pronamespace = (SELECT oid FROM pg_namespace WHERE nspname = 'public') AND proname = 'signin_retire') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: public.signin_retire is missing';
    END IF;
    -- Verify service_role can call each public wrapper.
    IF NOT has_function_privilege('service_role', 'public.signin_abort(text,text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: service_role lacks EXECUTE on public.signin_abort';
    END IF;
    IF NOT has_function_privilege('service_role', 'public.signin_who(text,text,text,jsonb)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: service_role lacks EXECUTE on public.signin_who';
    END IF;
    IF NOT has_function_privilege('service_role', 'public.signin_retire(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof_retire_structural: service_role lacks EXECUTE on public.signin_retire';
    END IF;
    RAISE NOTICE 'proof_retire_structural signin_retire_separated_from_signin_who pass=true';

    RAISE NOTICE '0147 all proof items passed — fixture rolled back; doors stand';
    RAISE EXCEPTION 'proof/0147/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0147/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0147%';
  ASSERT v_n = 0, 'proof-0147: ' || v_n || ' account rows remain after rollback';
  SELECT count(*) INTO v_n FROM vault.secrets WHERE name LIKE 'SUPABASE_OAUTH_TOKEN_902000%';
  ASSERT v_n = 0, 'proof-0147: ' || v_n || ' vault secrets remain after rollback';
  RAISE NOTICE 'proof/0147: nothing left behind';
END
$proof$;

-- migrations/0147_the_start_page_can_redeem_a_handoff.sql
-- Board 12488. Two changes.
--
-- 1. guardops.site_handoff_take — the door start.html calls to redeem the
--    handoff code that connect-supabase delivers after a successful sign-in.
--    Lock first, check the clock, mark used, return who the person is.
--    Expired or already-used codes get a plain refusal, never an error.
--    public.site_handoff_take is the wrapper callable by anon via REST.
--
-- 2. guardops.signin_who — additional external_id lookup (bug 4 fix).
--    If no customer_org row matches, also try the customer table by provider
--    + external_id before minting a new house. Handles sign-ins where
--    customer_org is not yet populated for this person (first sign-in after
--    the edge function was redirected to this project, or org table lagging).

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
   WHERE ca.id = v_hand.connected_account_id;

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
REVOKE ALL     ON FUNCTION public.site_handoff_take(text) FROM PUBLIC, authenticated;
GRANT  EXECUTE ON FUNCTION public.site_handoff_take(text) TO anon;

-- ========================================================================
-- FUNCTION: signin_who — also match by external_id (bug 4 fix)
-- If customer_org has no row for any of the presented orgs, fall back to
-- looking up the customer by their own stable external_id. This handles
-- the first sign-in on this project by someone whose customer_org rows
-- were not yet populated, so they are not minted as a second customer.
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

  -- 1b. If not found by org, try matching by their own external_id.
  --     Handles sign-ins where customer_org is not yet populated for this person,
  --     so they are not minted as a second customer when their org table is lagging.
  IF v_customer IS NULL AND btrim(COALESCE(p_external_id, '')) <> '' THEN
    SELECT id INTO v_customer
      FROM guardops.customer
     WHERE provider    = 'supabase'
       AND external_id = btrim(p_external_id);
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

  -- Stamp the connected_account with the customer and account.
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
REVOKE ALL     ON FUNCTION guardops.signin_who(text, text, text, jsonb) FROM PUBLIC, anon, authenticated;
GRANT  EXECUTE ON FUNCTION guardops.signin_who(text, text, text, jsonb) TO service_role;

-- ========================================================================
-- PROOF
-- Board 12488 requirements:
--   1. site_handoff_take locks first (FOR UPDATE in body).
--   2. A code works once — second call returns already_used.
--   3. An expired code is refused in plain words.
--   4. anon can call public.site_handoff_take, service_role cannot call
--      guardops.site_handoff_take as anon.
--   5. signin_who finds a customer by external_id when customer_org has
--      no matching row.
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
  v_raised  boolean;
  v_why     text;
  v_result  jsonb;
  v_cust2   bigint;
  v_fndef   text;
  v_n       bigint;
BEGIN
  BEGIN

    -- proof 1: FOR UPDATE in site_handoff_take body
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
    INSERT INTO guardops.connected_account
        (account_id, customer_id, token_secret_name, status)
    VALUES (v_acct, v_cust, v_tok, 'ACTIVE')
    RETURNING id INTO v_conn;
    INSERT INTO guardops.site_handoff (code_hash, connected_account_id)
         VALUES (v_hash, v_conn);

    -- proof 2a: first call returns ok=true
    v_result := guardops.site_handoff_take(v_hash);
    RAISE NOTICE 'proof2a first_take=% want_ok=true pass=%', v_result, (v_result->>'ok' = 'true');
    IF (v_result->>'ok') <> 'true' THEN
      RAISE EXCEPTION '0147 proof2a: first site_handoff_take must return ok=true, got %', v_result;
    END IF;

    -- proof 2b: second call returns already_used
    v_result := guardops.site_handoff_take(v_hash);
    RAISE NOTICE 'proof2b second_take=% want_already_used pass=%', v_result, (v_result->>'why' = 'already used');
    IF (v_result->>'why') <> 'already used' THEN
      RAISE EXCEPTION '0147 proof2b: second take must return already_used, got %', v_result;
    END IF;

    -- proof 3: expired code is refused in plain words
    INSERT INTO guardops.site_handoff (code_hash, connected_account_id, expires_at)
         VALUES (v_hash2, v_conn, clock_timestamp() - interval '1 second');
    v_result := guardops.site_handoff_take(v_hash2);
    RAISE NOTICE 'proof3 expired_take=% want_too_late pass=%', v_result, (v_result->>'why' = 'too late');
    IF (v_result->>'why') <> 'too late' THEN
      RAISE EXCEPTION '0147 proof3: expired code must return too_late, got %', v_result;
    END IF;

    -- proof 4: anon can call public.site_handoff_take
    IF NOT has_function_privilege('anon', 'public.site_handoff_take(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof4: anon must have EXECUTE on public.site_handoff_take';
    END IF;
    -- service_role cannot call guardops.site_handoff_take directly as anon
    IF has_function_privilege('anon', 'guardops.site_handoff_take(text)', 'EXECUTE') THEN
      RAISE EXCEPTION '0147 proof4: anon must not have EXECUTE on guardops.site_handoff_take';
    END IF;
    RAISE NOTICE 'proof4 anon_grant pass=true';

    -- proof 5: signin_who finds a customer by external_id when customer_org has no row
    INSERT INTO guardops.connected_account
        (account_id, token_secret_name, status)
    VALUES (v_acct, v_tok2, 'ACTIVE')
    RETURNING id INTO v_conn;

    -- No customer_org rows exist for this customer yet — only their external_id.
    v_cust2 := guardops.signin_who(
        v_tok2,
        'proof-0147-ext',      -- existing external_id, no customer_org row
        NULL,
        '[]'::jsonb            -- empty orgs — only external_id can match
    );
    RAISE NOTICE 'proof5 signin_who_by_ext_id cust=% want=% pass=%', v_cust2, v_cust, (v_cust2 = v_cust);
    IF v_cust2 <> v_cust THEN
      RAISE EXCEPTION '0147 proof5: signin_who must find existing customer by external_id, got % want %', v_cust2, v_cust;
    END IF;
    RAISE NOTICE 'proof5 external_id_fallback pass=true';

    RAISE NOTICE '0147 all proof items passed — fixture rolled back; doors stand';
    RAISE EXCEPTION 'proof/0147/rollback';

  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM = 'proof/0147/rollback' THEN NULL;
    ELSE RAISE;
    END IF;
  END;

  SELECT count(*) INTO v_n FROM guardops.account WHERE name LIKE 'proof-0147%';
  ASSERT v_n = 0, 'proof-0147: ' || v_n || ' account rows remain after rollback';
  RAISE NOTICE 'proof/0147: nothing left behind';
END
$proof$;
